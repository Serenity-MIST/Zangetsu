package com.spyou.watch_app

import androidx.media3.common.C
import androidx.media3.common.Format
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, sdk = [34])
class TvSubtitleChoiceTest {
    private fun track(language: String?, label: String?, flags: Int = 0): Format =
        Format.Builder().setLanguage(language).setLabel(label).setSelectionFlags(flags).build()

    @Test fun prefersTheFullTrackOverForcedAndCaptions() {
        val tracks = listOf(
            track("en", "English (Forced)"), track("en", "English (CC)"),
            track("ar", "Arabic"), track("en", "English"),
        )
        assertEquals(3, TvSubtitleChoice.pick(tracks, "en"))
        assertEquals(1, TvSubtitleChoice.pick(tracks.take(3), "en"))
        assertEquals(0, TvSubtitleChoice.pick(tracks.take(1), "en"))
        assertEquals(1, TvSubtitleChoice.pick(
            listOf(track("en", "Main", C.SELECTION_FLAG_FORCED), track("en", "Main")), "en"))
    }

    @Test fun exactPickWinsOverTheLanguage() {
        val tracks = listOf(track("en", "English"), track("en", "English (CC)"))
        assertEquals(1, TvSubtitleChoice.pick(tracks, "en", "English (CC)"))
        assertEquals(0, TvSubtitleChoice.pick(tracks, "en", "Gone"))
    }

    @Test fun readsCodesNamesAndLabels() {
        assertEquals(0, TvSubtitleChoice.pick(listOf(track("eng", null)), "en"))
        assertEquals(0, TvSubtitleChoice.pick(listOf(track("en-US", null)), "en"))
        assertEquals(0, TvSubtitleChoice.pick(listOf(track("English", null)), "en"))
        assertEquals(0, TvSubtitleChoice.pick(listOf(track(null, "English - Full")), "en"))
        assertNull(TvSubtitleChoice.pick(listOf(track("bn", "Bengali")), "en"))
    }

    @Test fun autoAndOffPickNothing() {
        val tracks = listOf(track("en", "English"))
        assertNull(TvSubtitleChoice.pick(tracks, ""))
        assertNull(TvSubtitleChoice.pick(tracks, TvSubtitleChoice.OFF))
    }
}
