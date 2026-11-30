import '../playback/subtitle_language.dart';

/// Most tracks saved when no track matches the preferred language. Each HLS
/// rendition costs a playlist and its segments, so a stream listing dozens of
/// languages is not copied whole.
const int kSubtitleFallbackLimit = 8;

/// Labels that mark a partial track (only signs, songs or forced lines).
final RegExp _partialTrack = RegExp(
  r'\b(forced|signs?|songs?)\b',
  caseSensitive: false,
);

/// The subtitle tracks to save with a download, chosen before anything is
/// fetched.
///
/// With a language preference ([preference] is an ISO-639-1 code such as
/// `en`, or a language name), the one best complete track in that language
/// is chosen. Languages are matched loosely: codes (`en`, `eng`, `en-US`),
/// English and native names, decorated labels (`English [CC]`,
/// `Chinese - English`, `English (SDH)`), case and "sub" suffixes (`EngSub`, `Vietsub`, `indosub`).
/// A track whose language field matches beats one that only mentions the
/// language in its label, and a complete track beats a forced/signs one.
///
/// When nothing matches the preference (or the preference is not a language
/// the app knows), the download is not left without subtitles: the best
/// English track is saved if there is one, otherwise every track, complete
/// ones first, up to [kSubtitleFallbackLimit]. That also covers unlabelled
/// tracks. Only `off` saves nothing.
List<T> downloadSubtitleSelection<T>(
  List<T> tracks,
  String preference, {
  required String Function(T) language,
  required String Function(T) label,
}) {
  if (tracks.isEmpty) return [];
  final pref = preference.trim();
  if (pref.toLowerCase() == 'off') return [];
  final wanted = _preferredLanguage(pref);
  if (wanted != null) {
    final best = _bestMatch(tracks, wanted, language: language, label: label);
    if (best != null) return [best];
  }
  // Nothing in the preferred language: English is the most useful second
  // choice for a foreign-language show.
  final english = languageByPref('en');
  if (english != null && english != wanted) {
    final best = _bestMatch(tracks, english, language: language, label: label);
    if (best != null) return [best];
  }
  final complete = [
    for (final track in tracks)
      if (!_partialTrack.hasMatch(label(track))) track,
  ];
  final partial = [
    for (final track in tracks)
      if (_partialTrack.hasMatch(label(track))) track,
  ];
  return [...complete, ...partial].take(kSubtitleFallbackLimit).toList();
}

/// A source offering this many subtitle tracks or fewer has every one saved
/// with a download; above it only English and the preferred language are.
const int kSubtitleSaveAllLimit = 3;

/// The subtitle tracks a download always saves, whatever the viewer's
/// subtitle setting is.
///
/// Saving is separate from showing: a viewer who watches with subtitles off,
/// picked the dub, or has no preferred language still gets the tracks on disk,
/// so the episode can be watched offline with subtitles later. Playback keeps
/// following the preference when it starts.
///
/// When the source offers [kSubtitleSaveAllLimit] tracks or fewer, all of them
/// are saved. With more, the best English track and the best track in the
/// preferred language ([preference]; `off`, empty or unknown mean none) are
/// saved. When neither is offered, the tracks are saved complete ones first,
/// up to [kSubtitleFallbackLimit], the same fallback as
/// [downloadSubtitleSelection].
List<T> downloadSubtitleSaveSelection<T>(
  List<T> tracks,
  String preference, {
  required String Function(T) language,
  required String Function(T) label,
}) {
  if (tracks.isEmpty) return [];
  if (tracks.length <= kSubtitleSaveAllLimit) return List<T>.of(tracks);
  final pref = preference.trim();
  final wanted = pref.toLowerCase() == 'off' ? null : _preferredLanguage(pref);
  final english = languageByPref('en');
  final picked = <T>[];
  // Preferred language first, so it gets the lower file number and is the
  // first track an offline player lists.
  for (final lang in [wanted, english]) {
    if (lang == null) continue;
    final best = _bestMatch(tracks, lang, language: language, label: label);
    if (best != null && !picked.contains(best)) picked.add(best);
  }
  if (picked.isNotEmpty) return picked;
  final complete = [
    for (final track in tracks)
      if (!_partialTrack.hasMatch(label(track))) track,
  ];
  final partial = [
    for (final track in tracks)
      if (_partialTrack.hasMatch(label(track))) track,
  ];
  return [...complete, ...partial].take(kSubtitleFallbackLimit).toList();
}

/// The language [preference] names: an ISO-639-1 code first, then any code,
/// English or native name the language list knows.
Language? _preferredLanguage(String preference) {
  if (preference.isEmpty) return null;
  return languageByPref(preference) ?? languageOfSource(preference);
}

/// True when [text] (a track's language or label) is in [lang].
bool subtitleTextMatches(String text, Language lang) {
  final value = text.trim();
  if (value.isEmpty) return false;
  if (matchesSourceLang(value, lang)) return true;
  // "EngSub", "ENG-SUBS", "Vietsub", "indosub": a code or short language
  // stem glued to "sub". Anchored on the left so "vietsub" reads "viet",
  // never "iet".
  for (final match in _gluedSub.allMatches(value.toLowerCase())) {
    final stem = match.group(1)!;
    final code = _subStems[stem] ?? stem;
    if (code == lang.iso1 || code == lang.iso2 || code == lang.iso2t) {
      return true;
    }
  }
  return false;
}

/// A language code or stem glued to "sub"/"subs", starting a word.
final RegExp _gluedSub = RegExp(r'(?:^|[^a-z])([a-z]{2,4}?)subs?\b');

/// Short language stems seen in fan-sub labels that are not ISO codes,
/// mapped to their ISO-639-1 code ("Vietsub", "Indosub", "Thaisub").
const Map<String, String> _subStems = {
  'viet': 'vi',
  'indo': 'id',
  'eng': 'en',
  'thai': 'th',
  'chi': 'zh',
  'chn': 'zh',
  'kor': 'ko',
  'jap': 'ja',
  'jpn': 'ja',
  'span': 'es',
  'esp': 'es',
  'ara': 'ar',
};

/// The best track of [tracks] in [lang], or null when none is.
T? _bestMatch<T>(
  List<T> tracks,
  Language lang, {
  required String Function(T) language,
  required String Function(T) label,
}) {
  T? best;
  var bestScore = 0;
  for (final track in tracks) {
    final byLanguage = subtitleTextMatches(language(track), lang);
    final byLabel = !byLanguage && subtitleTextMatches(label(track), lang);
    if (!byLanguage && !byLabel) continue;
    var score = byLanguage ? 4 : 2;
    if (!_partialTrack.hasMatch(label(track)) &&
        !_partialTrack.hasMatch(language(track))) {
      score += 1;
    }
    // Strictly greater: the first of equal tracks (the source's order) wins.
    if (score > bestScore) {
      best = track;
      bestScore = score;
    }
  }
  return best;
}
