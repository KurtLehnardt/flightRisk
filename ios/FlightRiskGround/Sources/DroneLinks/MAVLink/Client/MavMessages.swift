import Foundation

/// MAVLink command and message numbers the client uses.
enum MavIds {
    static let cmdNavReturnToLaunch = 20
    static let cmdNavLand = 21
    static let cmdNavTakeoff = 22
    static let cmdNavWaypoint = 16
    static let cmdDoSetMode = 176
    static let cmdDoChangeSpeed = 178
    static let cmdMissionStart = 300
    static let cmdComponentArmDisarm = 400
    static let cmdSetMessageInterval = 511
    static let cmdRequestMessage = 512

    static let msgHeartbeat = 0
    static let msgSysStatus = 1
    static let msgGpsRawInt = 24
    static let msgGlobalPositionInt = 33
    static let msgMissionCurrent = 42
    static let msgBatteryStatus = 147
    static let msgAutopilotVersion = 148
    static let msgHomePosition = 242
    static let msgExtendedSysState = 245

    /// Message intervals requested at connect: message id and interval in microseconds.
    static let streams: [(msgid: Int, intervalUs: Int)] = [
        (msgGlobalPositionInt, 200_000),
        (msgSysStatus, 1_000_000),
        (msgBatteryStatus, 1_000_000),
        (msgGpsRawInt, 1_000_000),
        (msgExtendedSysState, 1_000_000),
        (msgMissionCurrent, 1_000_000),
    ]

    static func commandName(_ command: Int) -> String {
        switch command {
        case cmdNavReturnToLaunch: return "NAV_RETURN_TO_LAUNCH"
        case cmdNavLand: return "NAV_LAND"
        case cmdDoSetMode: return "DO_SET_MODE"
        case cmdMissionStart: return "MISSION_START"
        case cmdComponentArmDisarm: return "COMPONENT_ARM_DISARM"
        case cmdSetMessageInterval: return "SET_MESSAGE_INTERVAL"
        case cmdRequestMessage: return "REQUEST_MESSAGE"
        default: return "CMD_\(command)"
        }
    }

    /// The wire id of a message of the subset.
    static func id(of message: MAVLinkMessage) -> Int? {
        MAVLinkCodec.layoutsByName[message.name].map { Int($0.id) }
    }
}

/// Builders for the messages the phone sends.
enum MavMessages {
    static let frameGlobal = 0
    static let frameGlobalRelativeAlt = 3
    static let frameMission = 2

    private static func i(_ v: Int) -> MAVLinkValue { .int(Int64(v)) }

    /// The GCS heartbeat: type GCS, autopilot invalid, active.
    static func heartbeat() -> MAVLinkMessage {
        MAVLinkMessage("HEARTBEAT", [
            "type": i(6), "autopilot": i(8), "base_mode": i(0), "custom_mode": i(0),
            "system_status": i(4), "mavlink_version": i(3),
        ])
    }

    static func commandLong(
        targetSystem: Int, targetComponent: Int, command: Int, confirmation: Int, params: [Float]
    ) -> MAVLinkMessage {
        var fields: [String: MAVLinkValue] = [
            "target_system": i(targetSystem), "target_component": i(targetComponent),
            "command": i(command), "confirmation": i(confirmation),
        ]
        for n in 0..<7 { fields["param\(n + 1)"] = .float(n < params.count ? params[n] : 0) }
        return MAVLinkMessage("COMMAND_LONG", fields)
    }

    static func paramRequestRead(targetSystem: Int, targetComponent: Int, name: String) -> MAVLinkMessage {
        MAVLinkMessage("PARAM_REQUEST_READ", [
            "target_system": i(targetSystem), "target_component": i(targetComponent),
            "param_id": .string(name), "param_index": i(-1),
        ])
    }

    static func missionCount(targetSystem: Int, targetComponent: Int, count: Int) -> MAVLinkMessage {
        MAVLinkMessage("MISSION_COUNT", [
            "target_system": i(targetSystem), "target_component": i(targetComponent),
            "count": i(count), "mission_type": i(0),
        ])
    }

    static func missionItemInt(
        targetSystem: Int, targetComponent: Int, seq: Int, frame: Int, command: Int,
        p1: Float, p2: Float, p3: Float, p4: Float, x: Int, y: Int, z: Float
    ) -> MAVLinkMessage {
        MAVLinkMessage("MISSION_ITEM_INT", [
            "target_system": i(targetSystem), "target_component": i(targetComponent),
            "seq": i(seq), "frame": i(frame), "command": i(command),
            "current": i(0), "autocontinue": i(1),
            "param1": .float(p1), "param2": .float(p2), "param3": .float(p3), "param4": .float(p4),
            "x": i(x), "y": i(y), "z": .float(z), "mission_type": i(0),
        ])
    }

    /// The mission items of an upload, in wire order. ArduPilot gets a home placeholder at sequence 0.
    /// Returns nil when ArduPilot is given no home point.
    static func missionItems(
        autopilot: Autopilot, home: HomePoint?, items: [MavMissionItem], targetSystem: Int, targetComponent: Int
    ) -> [MAVLinkMessage]? {
        var out: [MAVLinkMessage] = []
        if autopilot == .ardupilot {
            guard let h = home else { return nil }
            out.append(missionItemInt(
                targetSystem: targetSystem, targetComponent: targetComponent, seq: 0, frame: frameGlobal,
                command: MavIds.cmdNavWaypoint, p1: 0, p2: 0, p3: 0, p4: 0, x: h.latE7, y: h.lonE7, z: 0))
        }
        for item in items {
            let seq = out.count
            switch item {
            case let .takeoff(lat, lon, altCm):
                // Mission items hold altitudes above home (frame 3); yaw is NaN so the vehicle keeps its heading.
                out.append(missionItemInt(
                    targetSystem: targetSystem, targetComponent: targetComponent, seq: seq,
                    frame: frameGlobalRelativeAlt, command: MavIds.cmdNavTakeoff,
                    p1: 0, p2: 0, p3: 0, p4: .nan, x: lat, y: lon, z: Float(altCm) / 100))
            case let .waypoint(lat, lon, altCm):
                out.append(missionItemInt(
                    targetSystem: targetSystem, targetComponent: targetComponent, seq: seq,
                    frame: frameGlobalRelativeAlt, command: MavIds.cmdNavWaypoint,
                    p1: 0, p2: 0, p3: 0, p4: .nan, x: lat, y: lon, z: Float(altCm) / 100))
            case let .speed(cmPerS):
                // Speed and return items carry no position, so their frame is the mission frame 2.
                out.append(missionItemInt(
                    targetSystem: targetSystem, targetComponent: targetComponent, seq: seq,
                    frame: frameMission, command: MavIds.cmdDoChangeSpeed,
                    p1: 1, p2: Float(cmPerS) / 100, p3: -1, p4: 0, x: 0, y: 0, z: 0))
            case .return:
                out.append(missionItemInt(
                    targetSystem: targetSystem, targetComponent: targetComponent, seq: seq,
                    frame: frameMission, command: MavIds.cmdNavReturnToLaunch,
                    p1: 0, p2: 0, p3: 0, p4: 0, x: 0, y: 0, z: 0))
            }
        }
        return out
    }
}
