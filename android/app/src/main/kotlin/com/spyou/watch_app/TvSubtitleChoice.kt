package com.spyou.watch_app

import androidx.media3.common.C
import androidx.media3.common.Format
import java.util.Locale

/** Finds the subtitle track that fits what the viewer asked for on TV. */
internal object TvSubtitleChoice {
    /** The setting that means "no subtitles on any video". */
    const val OFF = "off"

    private val partial = Regex("forced|signs|songs", RegexOption.IGNORE_CASE)
    private val captions = Regex("\\b(cc|sdh)\\b", RegexOption.IGNORE_CASE)

    /**
     * Index of the best track in [formats], or null when none fits.
     *
     * A track named [label] wins, so an exact pick such as "English (CC)" survives
     * an episode change. Otherwise the first full track in [language] (a two-letter
     * code) is used, then captions, and a forced or signs-only track last.
     */
    fun pick(formats: List<Format>, language: String, label: String? = null): Int? {
        if (!label.isNullOrBlank()) {
            val named = formats.indexOfFirst { it.label == label }
            if (named >= 0) return named
        }
        if (language.isEmpty() || language == OFF) return null
        return formats.indices.filter { matches(formats[it], language) }.minByOrNull { rank(formats[it]) }
    }

    private fun rank(f: Format): Int = when {
        f.selectionFlags and C.SELECTION_FLAG_FORCED != 0 || partial.containsMatchIn(f.label.orEmpty()) -> 2
        captions.containsMatchIn(f.label.orEmpty()) -> 1
        else -> 0
    }

    /** Sources give a code ("en", "eng", "en-US") or a name ("English"). */
    private fun matches(f: Format, wanted: String): Boolean {
        val locale = Locale.forLanguageTag(wanted)
        val names = listOf(locale.getDisplayLanguage(Locale.ENGLISH), locale.getDisplayLanguage(locale))
            .filter { it.length > 2 }
        val code = f.language.orEmpty().replace('_', '-').lowercase().substringBefore('-')
        if (code == wanted) return true
        if (code.isNotEmpty() && names.any { it.equals(code, ignoreCase = true) }) return true
        if (code.length in 2..3 && code != "und") {
            return try { Locale.forLanguageTag(code).isO3Language == locale.isO3Language } catch (_: Exception) { false }
        }
        return names.any { f.label.orEmpty().startsWith(it, ignoreCase = true) }
    }
}
