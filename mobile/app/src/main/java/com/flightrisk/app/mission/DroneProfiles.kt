package com.flightrisk.app.mission

import com.flightrisk.mission.params.PhoneParams
import java.io.File
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive

enum class DroneType(val wire: String, val profile: String, val iconKey: String) {
    TELLO("tello", PhoneParams.PROFILE_TELLO, "tello"),
    MAVLINK("mavlink", PhoneParams.PROFILE_GENERIC, "multirotor"),
    ;

    companion object {
        fun fromWire(wire: String?): DroneType? = entries.firstOrNull { it.wire == wire }
    }
}

/**
 * A drone the user added on the Drones screen. [address] is the `host:port` of a MAVLink drone and empty for a
 * Tello. [name] is what the screens show.
 */
data class DroneProfile(val id: String, val type: DroneType, val name: String, val address: String = "")

/** The saved drone list: what the user added, so the Drones screen is the same after a restart. */
interface DroneProfileStore {
    fun load(): List<DroneProfile>

    fun save(profiles: List<DroneProfile>)
}

/**
 * A file `drone-profiles.json` inside the mission log directory. "Delete local data" deletes that whole directory,
 * so the saved drones go with the logs.
 */
class FileDroneProfileStore(private val file: File) : DroneProfileStore {
    override fun load(): List<DroneProfile> = try {
        if (!file.isFile) {
            emptyList()
        } else {
            Json.parseToJsonElement(file.readText(Charsets.UTF_8)).jsonArray.mapNotNull { element ->
                val o = element.jsonObject
                val type = DroneType.fromWire(o["type"]?.jsonPrimitive?.contentOrNull) ?: return@mapNotNull null
                val id = o["id"]?.jsonPrimitive?.contentOrNull ?: return@mapNotNull null
                val name = o["name"]?.jsonPrimitive?.contentOrNull ?: return@mapNotNull null
                DroneProfile(id, type, name, o["address"]?.jsonPrimitive?.contentOrNull.orEmpty())
            }
        }
    } catch (_: Exception) {
        emptyList()
    }

    override fun save(profiles: List<DroneProfile>) {
        val json = JsonArray(
            profiles.map {
                JsonObject(
                    mapOf(
                        "id" to JsonPrimitive(it.id),
                        "type" to JsonPrimitive(it.type.wire),
                        "name" to JsonPrimitive(it.name),
                        "address" to JsonPrimitive(it.address),
                    ),
                )
            },
        )
        runCatching {
            file.parentFile?.mkdirs()
            file.writeText(json.toString(), Charsets.UTF_8)
        }
    }
}

class MemoryDroneProfileStore(var profiles: List<DroneProfile> = emptyList()) : DroneProfileStore {
    override fun load(): List<DroneProfile> = profiles

    override fun save(profiles: List<DroneProfile>) {
        this.profiles = profiles
    }
}
