package com.flightrisk.mission.drone.mavlink

import com.divpundir.mavlink.api.MavBitmaskValue
import com.divpundir.mavlink.api.MavEnumValue
import com.divpundir.mavlink.api.wrap
import com.divpundir.mavlink.definitions.common.CommandLong
import com.divpundir.mavlink.definitions.common.MavCmd
import com.divpundir.mavlink.definitions.common.MavFrame
import com.divpundir.mavlink.definitions.common.MavMissionType
import com.divpundir.mavlink.definitions.common.MissionCount
import com.divpundir.mavlink.definitions.common.MissionItemInt
import com.divpundir.mavlink.definitions.common.ParamRequestRead
import com.divpundir.mavlink.definitions.minimal.Heartbeat
import com.divpundir.mavlink.definitions.minimal.MavAutopilot
import com.divpundir.mavlink.definitions.minimal.MavModeFlag
import com.divpundir.mavlink.definitions.minimal.MavState
import com.divpundir.mavlink.definitions.minimal.MavType

/** MAVLink command and message numbers the client uses. */
internal object MavIds {
    const val CMD_NAV_RETURN_TO_LAUNCH = 20
    const val CMD_NAV_LAND = 21
    const val CMD_NAV_TAKEOFF = 22
    const val CMD_NAV_WAYPOINT = 16
    const val CMD_DO_SET_MODE = 176
    const val CMD_DO_CHANGE_SPEED = 178
    const val CMD_MISSION_START = 300
    const val CMD_COMPONENT_ARM_DISARM = 400
    const val CMD_SET_MESSAGE_INTERVAL = 511
    const val CMD_REQUEST_MESSAGE = 512

    const val MSG_HEARTBEAT = 0
    const val MSG_SYS_STATUS = 1
    const val MSG_GPS_RAW_INT = 24
    const val MSG_GLOBAL_POSITION_INT = 33
    const val MSG_MISSION_CURRENT = 42
    const val MSG_BATTERY_STATUS = 147
    const val MSG_AUTOPILOT_VERSION = 148
    const val MSG_HOME_POSITION = 242
    const val MSG_EXTENDED_SYS_STATE = 245

    /** Message intervals requested at connect: message id and interval in microseconds. */
    val STREAMS: List<Pair<Int, Int>> = listOf(
        MSG_GLOBAL_POSITION_INT to 200_000,
        MSG_SYS_STATUS to 1_000_000,
        MSG_BATTERY_STATUS to 1_000_000,
        MSG_GPS_RAW_INT to 1_000_000,
        MSG_EXTENDED_SYS_STATE to 1_000_000,
        MSG_MISSION_CURRENT to 1_000_000,
    )

    fun commandName(command: Int): String = when (command) {
        CMD_NAV_RETURN_TO_LAUNCH -> "NAV_RETURN_TO_LAUNCH"
        CMD_NAV_LAND -> "NAV_LAND"
        CMD_DO_SET_MODE -> "DO_SET_MODE"
        CMD_MISSION_START -> "MISSION_START"
        CMD_COMPONENT_ARM_DISARM -> "COMPONENT_ARM_DISARM"
        CMD_SET_MESSAGE_INTERVAL -> "SET_MESSAGE_INTERVAL"
        CMD_REQUEST_MESSAGE -> "REQUEST_MESSAGE"
        else -> "CMD_$command"
    }
}

/** Builders for the messages the phone sends. */
internal object MavMessages {
    /** The GCS heartbeat: type GCS, autopilot invalid, active. */
    fun heartbeat(): Heartbeat = Heartbeat {
        type = MavType.GCS.wrap()
        autopilot = MavAutopilot.INVALID.wrap()
        baseMode = MavBitmaskValue.fromValue(0u)
        customMode = 0u
        systemStatus = MavState.ACTIVE.wrap()
        mavlinkVersion = 3u
    }

    @Suppress("LongParameterList")
    fun commandLong(
        targetSystem: Int,
        targetComponent: Int,
        command: Int,
        confirmation: Int,
        p1: Float = 0f,
        p2: Float = 0f,
        p3: Float = 0f,
        p4: Float = 0f,
        p5: Float = 0f,
        p6: Float = 0f,
        p7: Float = 0f,
    ): CommandLong = CommandLong {
        this.targetSystem = targetSystem.toUByte()
        this.targetComponent = targetComponent.toUByte()
        this.command = MavEnumValue.fromValue<MavCmd>(command.toUInt())
        this.confirmation = confirmation.toUByte()
        param1 = p1
        param2 = p2
        param3 = p3
        param4 = p4
        param5 = p5
        param6 = p6
        param7 = p7
    }

    fun paramRequestRead(targetSystem: Int, targetComponent: Int, name: String): ParamRequestRead = ParamRequestRead {
        this.targetSystem = targetSystem.toUByte()
        this.targetComponent = targetComponent.toUByte()
        paramId = name
        paramIndex = -1
    }

    fun missionCount(targetSystem: Int, targetComponent: Int, count: Int): MissionCount = MissionCount {
        this.targetSystem = targetSystem.toUByte()
        this.targetComponent = targetComponent.toUByte()
        this.count = count.toUShort()
        missionType = MavMissionType.MISSION.wrap()
    }

    @Suppress("LongParameterList")
    fun missionItemInt(
        targetSystem: Int,
        targetComponent: Int,
        seq: Int,
        frame: Int,
        command: Int,
        p1: Float,
        p2: Float,
        p3: Float,
        p4: Float,
        x: Int,
        y: Int,
        z: Float,
    ): MissionItemInt = MissionItemInt {
        this.targetSystem = targetSystem.toUByte()
        this.targetComponent = targetComponent.toUByte()
        this.seq = seq.toUShort()
        this.frame = MavEnumValue.fromValue<MavFrame>(frame.toUInt())
        this.command = MavEnumValue.fromValue<MavCmd>(command.toUInt())
        current = 0u
        autocontinue = 1u
        param1 = p1
        param2 = p2
        param3 = p3
        param4 = p4
        this.x = x
        this.y = y
        this.z = z
        missionType = MavMissionType.MISSION.wrap()
    }

    /** The mission items of an upload, in wire order. ArduPilot gets a home placeholder at sequence 0. */
    fun missionItems(
        autopilot: Autopilot,
        home: HomePoint?,
        items: List<MissionItem>,
        targetSystem: Int,
        targetComponent: Int,
    ): List<MissionItemInt> {
        val out = ArrayList<MissionItemInt>(items.size + 1)
        if (autopilot == Autopilot.ARDUPILOT) {
            val h = requireNotNull(home) { "ArduPilot needs the home point for the placeholder item" }
            out += missionItemInt(
                targetSystem, targetComponent, 0, FRAME_GLOBAL, MavIds.CMD_NAV_WAYPOINT,
                0f, 0f, 0f, 0f, h.latE7, h.lonE7, 0f,
            )
        }
        for (item in items) {
            val seq = out.size
            out += when (item) {
                // Mission items hold altitudes above home (frame 3); yaw is NaN so the vehicle keeps its heading.
                is MissionItem.Takeoff -> missionItemInt(
                    targetSystem, targetComponent, seq, FRAME_GLOBAL_RELATIVE_ALT, MavIds.CMD_NAV_TAKEOFF,
                    0f, 0f, 0f, Float.NaN, item.latE7, item.lonE7, item.altCm / 100f,
                )
                is MissionItem.Waypoint -> missionItemInt(
                    targetSystem, targetComponent, seq, FRAME_GLOBAL_RELATIVE_ALT, MavIds.CMD_NAV_WAYPOINT,
                    0f, 0f, 0f, Float.NaN, item.latE7, item.lonE7, item.altCm / 100f,
                )
                // Speed and return items carry no position, so their frame is the mission frame 2.
                is MissionItem.Speed -> missionItemInt(
                    targetSystem, targetComponent, seq, FRAME_MISSION, MavIds.CMD_DO_CHANGE_SPEED,
                    1f, item.cmPerS / 100f, -1f, 0f, 0, 0, 0f,
                )
                MissionItem.Return -> missionItemInt(
                    targetSystem, targetComponent, seq, FRAME_MISSION, MavIds.CMD_NAV_RETURN_TO_LAUNCH,
                    0f, 0f, 0f, 0f, 0, 0, 0f,
                )
            }
        }
        return out
    }

    const val FRAME_GLOBAL = 0
    const val FRAME_GLOBAL_RELATIVE_ALT = 3
    const val FRAME_MISSION = 2
}
