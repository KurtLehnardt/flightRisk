package com.flightrisk.app.mission

import com.flightrisk.app.privacy.SavedDataEraser
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class DroneProfilesTest {
    @get:Rule val tmp = TemporaryFolder()

    @Test
    fun savedDronesSurviveARestart() {
        val file = File(tmp.root, "missions/drone-profiles.json")
        val saved = listOf(
            DroneProfile("drone-1-tello", DroneType.TELLO, "Tello"),
            DroneProfile("drone-2-mavlink", DroneType.MAVLINK, "Drone 1", "192.168.4.1:14550"),
        )
        FileDroneProfileStore(file).save(saved)
        assertEquals(saved, FileDroneProfileStore(file).load())
    }

    @Test
    fun aMissingOrDamagedFileLoadsAsNoDrones() {
        val file = File(tmp.root, "drone-profiles.json")
        assertTrue(FileDroneProfileStore(file).load().isEmpty())
        file.writeText("not json")
        assertTrue(FileDroneProfileStore(file).load().isEmpty())
    }

    @Test
    fun deleteLocalDataRemovesTheDroneListAndTheLogs() {
        val dir = File(tmp.root, "missions").apply { mkdirs() }
        File(dir, "drone-profiles.json").writeText("[]")
        File(dir, "mission.jsonl").writeText("{}")
        val directories = SavedDataEraser.directoriesIn(tmp.root)
        assertTrue(directories.any { it.name == "missions" })
        directories.forEach { SavedDataEraser.deleteContents(it) }
        assertTrue(dir.isDirectory)
        assertFalse(File(dir, "drone-profiles.json").exists())
        assertFalse(File(dir, "mission.jsonl").exists())
    }
}
