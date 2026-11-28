import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

import '../environment.dart';
import '../supabase/supabase_service.dart';
import 'profile_avatar_reference.dart';

class KlipyGif {
  const KlipyGif({
    required this.slug,
    required this.title,
    required this.thumbnailUrl,
    required this.avatarUrl,
  });

  final String slug;
  final String title;
  final String thumbnailUrl;
  final String avatarUrl;

  static KlipyGif? fromJson(Object? value) {
    if (value is! Map) return null;
    final slug = value['slug'];
    if (slug is! String ||
        klipyAvatarSlug(klipyAvatarReference(slug)) == null) {
      return null;
    }
    final files = value['file'];
    if (files is! Map) return null;
    final thumbnail = _mediaUrl(files, const ['xs', 'sm', 'md', 'hd']);
    final avatar = _mediaUrl(files, const ['sm', 'md', 'xs', 'hd']);
    if (thumbnail == null || avatar == null) return null;
    // Remember the larger rendition for Windows drawing only; what gets
    // saved (avatarUrl) stays the same 'sm' file on every platform.
    final large = _mediaUrl(files, const ['md', 'hd']);
    if (large != null && large != avatar) {
      rememberKlipyLargeAvatarUrl(avatar, large);
    }
    final title = value['title'];
    return KlipyGif(
      slug: slug,
      title: title is String ? title : '',
      thumbnailUrl: thumbnail,
      avatarUrl: avatar,
    );
  }
}

class KlipyGifService {
  KlipyGifService(
    this._dio, {
    required String baseUrl,
    required String? Function() accessToken,
  }) : _baseUrl = baseUrl.replaceFirst(RegExp(r'/+$'), ''),
       _accessToken = accessToken;

  static final shared = KlipyGifService(
    Dio(
      BaseOptions(
        connectTimeout: const Duration(seconds: 8),
        receiveTimeout: const Duration(seconds: 8),
      ),
    ),
    baseUrl:
        '${Environment.vpsSyncUrl.replaceFirst(RegExp(r'/+$'), '')}/klipy/v1',
    accessToken: () {
      try {
        return SupabaseService().client.auth.currentSession?.accessToken;
      } catch (_) {
        return null;
      }
    },
  );

  final Dio _dio;
  final String _baseUrl;
  final String? Function() _accessToken;
  final Map<String, Future<String?>> _avatarUrls = {};

  bool get isConfigured {
    final uri = Uri.tryParse(_baseUrl);
    return uri != null &&
        uri.scheme == 'https' &&
        uri.host.isNotEmpty &&
        uri.userInfo.isEmpty &&
        !uri.hasQuery &&
        !uri.hasFragment;
  }

  bool get isSignedIn => _token != null;

  String? get _token {
    try {
      final token = _accessToken()?.trim();
      return token == null || token.isEmpty ? null : token;
    } catch (_) {
      return null;
    }
  }

  Options? get _authOptions {
    final token = _token;
    if (!isConfigured || token == null) return null;
    return Options(headers: {'Authorization': 'Bearer $token'});
  }

  Future<List<KlipyGif>> search(
    String query, {
    CancelToken? cancelToken,
  }) async {
    final options = _authOptions;
    if (options == null || query.trim().isEmpty) return const [];
    final response = await _dio.get<dynamic>(
      _url('gifs/search'),
      queryParameters: {'q': query},
      options: options,
      cancelToken: cancelToken,
    );
    return _rows(
      response.data,
    ).map(KlipyGif.fromJson).whereType<KlipyGif>().toList(growable: false);
  }

  /// Resolves older profiles that stored only a KLIPY slug.
  Future<String?> avatarUrlForSlug(String slug) {
    if (_authOptions == null ||
        klipyAvatarSlug(klipyAvatarReference(slug)) == null) {
      return Future.value(null);
    }
    return _avatarUrls.putIfAbsent(slug, () => _resolveAvatar(slug));
  }

  Future<void> registerSelection(KlipyGif gif, String query) async {
    final options = _authOptions;
    if (options == null) return;
    try {
      await _dio.post<void>(
        _url('gifs/share/${Uri.encodeComponent(gif.slug)}'),
        data: {'q': query},
        options: options,
      );
    } catch (_) {
      // Selection still works if KLIPY's optional usage-tracking call fails.
    }
  }

  Future<String?> _resolveAvatar(String slug) async {
    try {
      final options = _authOptions;
      if (options == null) return null;
      final response = await _dio.get<dynamic>(
        _url('gifs/items'),
        queryParameters: {'slugs': slug},
        options: options,
      );
      for (final row in _rows(response.data)) {
        final gif = KlipyGif.fromJson(row);
        if (gif?.slug == slug) return gif?.avatarUrl;
      }
    } catch (_) {
      // Keep profile rendering usable when the provider is offline.
      _avatarUrls.remove(slug);
    }
    return null;
  }

  String _url(String path) => '$_baseUrl/$path';

  static List<Object?> _rows(Object? body) {
    if (body is! Map || body['result'] != true) return const [];
    final data = body['data'];
    if (data is! Map || data['data'] is! List) return const [];
    return (data['data'] as List).cast<Object?>();
  }
}

/// Stored avatar URL ('sm' file) -> larger KLIPY rendition seen in a KLIPY
/// response this session. Only read when drawing on Windows; never saved.
final Map<String, String> _klipyLargeAvatarUrls = {};

/// Upper bound for [_klipyLargeAvatarUrls] so long search sessions stay small.
const int _klipyLargeAvatarUrlLimit = 512;

/// Records that [avatarUrl] has a larger KLIPY rendition at [largeUrl], so
/// Windows can draw the sharper file while the saved URL stays unchanged.
@visibleForTesting
void rememberKlipyLargeAvatarUrl(String avatarUrl, String largeUrl) {
  if (!isKlipyAvatarMediaUrl(avatarUrl) || !isKlipyAvatarMediaUrl(largeUrl)) {
    return;
  }
  _klipyLargeAvatarUrls.remove(avatarUrl);
  if (_klipyLargeAvatarUrls.length >= _klipyLargeAvatarUrlLimit) {
    _klipyLargeAvatarUrls.remove(_klipyLargeAvatarUrls.keys.first);
  }
  _klipyLargeAvatarUrls[avatarUrl] = largeUrl;
}

/// Clears the URLs remembered by [rememberKlipyLargeAvatarUrl] (tests only).
@visibleForTesting
void debugClearKlipyLargeAvatarUrls() => _klipyLargeAvatarUrls.clear();

/// Matches a standalone 'sm' size token in a KLIPY media path, as a folder
/// ('/sm/') or a file-name part ('-sm.', '_sm.'), keeping its separators.
final RegExp _klipySmallSizeToken = RegExp(r'([/_.-])sm(?=[/_.-])');

/// URL to DRAW for a stored KLIPY avatar [url] on Windows.
///
/// Windows shows avatars larger (the Who's watching picker and the title-bar
/// avatar on high-DPI screens), where the stored 'sm' file looks blurry. The
/// stored URL is never changed (phone and TV keep loading the same file);
/// only the drawing on Windows asks for the 'md' rendition: first from a
/// KLIPY response seen this session, then by swapping the 'sm' size token in
/// the URL when the layout carries one. Returns [url] itself on phone/TV,
/// for non-KLIPY URLs, or when no larger rendition can be found; callers
/// fall back to [url] if the larger file fails to load.
String klipyAvatarDisplayUrl(String url) {
  if (defaultTargetPlatform != TargetPlatform.windows) return url;
  if (!isKlipyAvatarMediaUrl(url)) return url;
  final known = _klipyLargeAvatarUrls[url];
  if (known != null) return known;
  final uri = Uri.parse(url);
  final path = uri.path;
  final matches = _klipySmallSizeToken.allMatches(path).toList();
  if (matches.isEmpty) return url;
  // Replace only the last token: it sits closest to the file name.
  final last = matches.last;
  final upgraded =
      '${path.substring(0, last.start)}${last.group(1)}md'
      '${path.substring(last.end)}';
  final result = uri.replace(path: upgraded).toString();
  return isKlipyAvatarMediaUrl(result) ? result : url;
}

String? _mediaUrl(Object? files, List<String> sizes) {
  if (files is! Map) return null;
  for (final size in sizes) {
    final formats = files[size];
    if (formats is! Map) continue;
    final image = formats['gif'];
    if (image is! Map || image['url'] is! String) continue;
    final value = image['url'] as String;
    if (isKlipyAvatarMediaUrl(value)) return value;
  }
  return null;
}
