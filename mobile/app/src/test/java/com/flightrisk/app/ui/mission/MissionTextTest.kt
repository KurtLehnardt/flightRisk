package com.flightrisk.app.ui.mission

import com.flightrisk.mission.checks.CheckProblem
import com.flightrisk.mission.checks.ProblemCodes
import com.flightrisk.mission.params.PhoneParams
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class MissionTextTest {
    @Test fun titlesAndHintsStayShort() {
        listOf(MissionText.TITLE_DRONES, MissionText.TITLE_PLAN, MissionText.TITLE_CHECK, MissionText.TITLE_FLY, MissionText.TITLE_DONE)
            .forEach { assertTrue(it, it.length <= MissionText.MAX_TITLE) }
        listOf(MissionText.HINT_DRONES, MissionText.HINT_PLAN, MissionText.HINT_CHECK, MissionText.HINT_FLY)
            .forEach { assertTrue(it, it.length <= MissionText.MAX_HINT) }
        MissionText.NETWORK_HINTS.forEach { assertTrue(it, it.length <= 80) }
    }

    @Test fun noRegistryIdOrTelloLimitInAnyString() {
        val ids = PhoneParams.rowsById.keys
        val strings = MissionText.allStaticStrings()
        for (s in strings) {
            ids.forEach { id -> assertFalse("$s names $id", s.contains(id)) }
            assertFalse(s, s.contains("tello.", ignoreCase = true))
            assertFalse(s, Regex("tello", RegexOption.IGNORE_CASE).containsMatchIn(s) && s != MissionText.ADD_TELLO)
        }
    }

    @Test fun capWarningIsWarningOnly() {
        val text = MissionText.CAP_WARNING_BODY + MissionText.CAP_WARNING_TITLE + MissionText.DISMISS + MissionText.NEVER_SHOW
        assertTrue(MissionText.CAP_WARNING_BODY.contains("400 ft"))
        listOf("jurisdiction", "responsible", "accept", "I agree").forEach { assertFalse(it, text.contains(it, ignoreCase = true)) }
    }

    @Test fun floorDialogWording() {
        assertEquals("Return at 20 %?", MissionText.floorDialogTitle(20))
        assertEquals("The drone may not get home.", MissionText.FLOOR_DIALOG_BODY_SUFFIX)
    }

    @Test fun problemWording() {
        val gps = CheckProblem(ProblemCodes.GPS_SATELLITES, value = 5.0, numbers = mapOf("need" to 8.0))
        assertEquals("GPS 5 sats, need 8", MissionText.problemText(gps, 1))
        val off = CheckProblem(ProblemCodes.HOME_OFFSET, value = 1200.0, numbers = mapOf("dx_cm" to -1200.0, "dy_cm" to 100.0))
        assertEquals("Move drone 2 about 12 m right", MissionText.problemText(off, 2))
        assertEquals("Drone not ready", MissionText.problemText(CheckProblem("zzz"), 1))
    }
}
