import Foundation
import MissionCore

// Types of the MAVLink client (spec section 5.3, tests/fixtures/mission_core/mavlink_transcripts.json).

/// The autopilots the client flies. Any other autopilot is refused at connect.
public enum Autopilot: String, Equatable, Sendable, CaseIterable {
    case ardupilot
    case px4

    public var wire: String { rawValue }

    /// The MAV_AUTOPILOT number.
    public var id: Int { self == .ardupilot ? 3 : 12 }

    public static func fromId(_ id: Int) -> Autopilot? { allCases.first { $0.id == id } }
}

/// What a flight mode means to the mission: the roles of the transcripts' `modes` table.
public enum ModeRole: String, Equatable, Sendable, CaseIterable {
    case mission
    case takeoff
    case hold
    case `return`
    case land
    case other

    public var wire: String { rawValue }
}

public struct ModeInfo: Equatable, Sendable {
    public let name: String
    public let role: ModeRole

    public init(_ name: String, _ role: ModeRole) {
        self.name = name
        self.role = role
    }
}

/// The three `MAV_CMD_DO_SET_MODE` parameters 1 to 3 that select a mode.
public struct SetModeParams: Equatable, Sendable {
    public let p1: Float
    public let p2: Float
    public let p3: Float
}

/// The flight mode tables of ArduCopter and PX4 and the `MAV_CMD_DO_SET_MODE` parameters of each role.
public enum MavModes {
    private static let ardupilot: [Int64: ModeInfo] = [
        0: ModeInfo("STABILIZE", .other),
        1: ModeInfo("ACRO", .other),
        2: ModeInfo("ALT_HOLD", .other),
        3: ModeInfo("AUTO", .mission),
        4: ModeInfo("GUIDED", .hold),
        5: ModeInfo("LOITER", .other),
        6: ModeInfo("RTL", .return),
        7: ModeInfo("CIRCLE", .other),
        9: ModeInfo("LAND", .land),
        16: ModeInfo("POSHOLD", .other),
        17: ModeInfo("BRAKE", .other),
        20: ModeInfo("GUIDED_NOGPS", .other),
        21: ModeInfo("SMART_RTL", .return),
        27: ModeInfo("AUTO_RTL", .return),
    ]

    private static let px4: [Int64: ModeInfo] = [
        65536: ModeInfo("MANUAL", .other),
        131_072: ModeInfo("ALTCTL", .other),
        196_608: ModeInfo("POSCTL", .other),
        17_039_360: ModeInfo("AUTO.READY", .other),
        33_816_576: ModeInfo("AUTO.TAKEOFF", .takeoff),
        50_593_792: ModeInfo("AUTO.LOITER", .hold),
        67_371_008: ModeInfo("AUTO.MISSION", .mission),
        84_148_224: ModeInfo("AUTO.RTL", .return),
        100_925_440: ModeInfo("AUTO.LAND", .land),
        151_257_088: ModeInfo("AUTO.PRECLAND", .land),
        327_680: ModeInfo("ACRO", .other),
        393_216: ModeInfo("OFFBOARD", .other),
        458_752: ModeInfo("STABILIZED", .other),
    ]

    /// The mode for `customMode` (an unsigned 32-bit value); an unknown one is `MODE_<n>` with role other.
    public static func lookup(_ autopilot: Autopilot, _ customMode: Int64) -> ModeInfo {
        table(autopilot)[customMode] ?? ModeInfo("MODE_\(customMode)", .other)
    }

    /// All known modes of `autopilot`, keyed by custom mode.
    public static func table(_ autopilot: Autopilot) -> [Int64: ModeInfo] {
        autopilot == .ardupilot ? ardupilot : px4
    }

    /// The `MAV_CMD_DO_SET_MODE` parameters that select `role`, or nil for a role the phone never commands
    /// by mode. ArduCopter: base mode flag, custom mode, 0. PX4: base mode flag, main mode AUTO (4), sub mode.
    public static func setModeParams(_ autopilot: Autopilot, _ role: ModeRole) -> SetModeParams? {
        switch (autopilot, role) {
        case (.ardupilot, .hold): return SetModeParams(p1: 1, p2: 4, p3: 0)
        case (.ardupilot, .mission): return SetModeParams(p1: 1, p2: 3, p3: 0)
        case (.ardupilot, .land): return SetModeParams(p1: 1, p2: 9, p3: 0)
        case (.px4, .hold): return SetModeParams(p1: 1, p2: 4, p3: 3)
        case (.px4, .mission): return SetModeParams(p1: 1, p2: 4, p3: 4)
        case (.px4, .land): return SetModeParams(p1: 1, p2: 4, p3: 6)
        default: return nil
        }
    }
}

/// `MAV_TYPE` values of multirotors, the only vehicles the client flies.
let multirotorTypes: Set<Int> = [2, 3, 13, 14, 15, 29, 35]

/// A number or text that explains a refusal (`mav_result`, `step`, `param_error`, `mission_result`, ...).
public enum MavDetail: Equatable, Sendable, ExpressibleByIntegerLiteral, ExpressibleByStringLiteral {
    case int(Int)
    case string(String)

    public init(integerLiteral value: Int) { self = .int(value) }
    public init(stringLiteral value: String) { self = .string(value) }
}

/// How an operation ended (plan section 2.2).
public enum MavOutcome<T> {
    case ok(T)
    /// The vehicle or the client said no. `reason` is a short code; `details` carries the numbers.
    case refused(String, [String: MavDetail] = [:])
    case timeout

    /// The reducer's outcome of this result.
    public var outcome: CommandOutcome {
        switch self {
        case .ok: return .ok
        case .refused: return .refused
        case .timeout: return .timeout
        }
    }

    /// The value of an ok result.
    public var value: T? {
        if case let .ok(v) = self { return v }
        return nil
    }
}

extension MavOutcome: Equatable where T: Equatable {}
extension MavOutcome: Sendable where T: Sendable {}

public struct ConnectInfo: Equatable, Sendable {
    public let sysid: Int
    public let compid: Int
    public let autopilot: Autopilot
    public let mavType: Int
}

public struct StreamsResult: Equatable, Sendable {
    public let accepted: [Int]
    public let refused: [Int]
}

public struct HomePosition: Equatable, Sendable {
    public let latE7: Int
    public let lonE7: Int
    public let altMm: Int

    public init(latE7: Int, lonE7: Int, altMm: Int) {
        self.latE7 = latE7
        self.lonE7 = lonE7
        self.altMm = altMm
    }
}

public struct AutopilotVersionInfo: Equatable, Sendable {
    public let version: String
    public let releaseType: Int
    public let capabilities: Int64
}

/// A parameter reading: `value` is decoded for the autopilot (byte-wise on PX4, a C cast on ArduPilot).
public struct ParamReading: Equatable, Sendable {
    public let name: String
    public let value: Double
    public let type: Int

    public init(name: String, value: Double, type: Int) {
        self.name = name
        self.value = value
        self.type = type
    }
}

public struct StatusText: Equatable, Sendable {
    public let severity: Int
    public let text: String
}

/// One item of a mission upload. Altitudes are metres above home times 100; speeds are cm/s.
public enum MavMissionItem: Equatable, Sendable {
    case takeoff(latE7: Int, lonE7: Int, altCm: Int)
    case speed(cmPerS: Int)
    case waypoint(latE7: Int, lonE7: Int, altCm: Int)
    case `return`
}

public struct HomePoint: Equatable, Sendable {
    public let latE7: Int
    public let lonE7: Int

    public init(latE7: Int, lonE7: Int) {
        self.latE7 = latE7
        self.lonE7 = lonE7
    }
}

/// The raw telemetry the client holds, each reading with the time it arrived (milliseconds on the client clock).
public struct MavSnapshot: Equatable, Sendable {
    public var linkUp = false
    public var controlLink = false
    public var sysid: Int?
    public var compid: Int?
    public var autopilot: Autopilot?
    public var armed: Bool?
    public var mode: String?
    public var role: ModeRole?
    public var commanded: Bool?
    public var latE7: Int?
    public var lonE7: Int?
    public var relAltMm: Int?
    public var headingCdeg: Int?
    public var positionAtMs: Int64?
    public var batteryPct: Int?
    public var batteryAtMs: Int64?
    public var voltageMv: Int?
    public var gpsFix: Int?
    public var satellites: Int?
    public var gpsAtMs: Int64?
    /// `on_ground`, `in_air`, `takeoff`, `landing` or nil.
    public var landed: String?
    public var landedAtMs: Int64?
    /// The plan's item index of the current mission item (the ArduPilot home placeholder is not counted).
    public var missionItem: Int?
    public var home: HomePosition?
}

/// Timing of the client, from the `timing` block of the transcripts.
public struct MavConfig: Equatable, Sendable {
    public var tries = 3
    public var retryMs: Int64 = 1000
    public var heartbeatMs: Int64 = 1000
    public var linkLossMs: Int64 = 3000
    public var missionIdleMs: Int64 = 3000
    /// Largest number of status texts kept.
    public var statusTextCap = 100

    public init() {}

    public init(tries: Int, retryMs: Int64, heartbeatMs: Int64, linkLossMs: Int64, missionIdleMs: Int64, statusTextCap: Int = 100) {
        self.tries = tries
        self.retryMs = retryMs
        self.heartbeatMs = heartbeatMs
        self.linkLossMs = linkLossMs
        self.missionIdleMs = missionIdleMs
        self.statusTextCap = statusTextCap
    }
}

/// How a vehicle is reached: `host:port` (the phone sends first) or `listen:port` (the phone waits and answers its source).
public enum MavAddress: Equatable, Sendable {
    /// The phone sends to `host`:`port` first.
    case host(String, Int)
    /// The phone listens on `port` and replies to whoever sends.
    case listen(Int)
    /// A TCP connection to `host`:`port`, for SITL (`tcpout://127.0.0.1:5760`). Only the test transport opens it.
    case tcpOut(String, Int)

    public static let defaultListenPort = 14550

    /// Parses `host:port`, `listen:port` (or `listen`, port 14550), `udpout://host:port` (host mode),
    /// `udpin://host:port` (listen mode on the port, the host part is ignored) and `tcpout://host:port`.
    /// Returns nil for anything else.
    public static func parse(_ text: String) -> MavAddress? {
        let t = text.trimmingCharacters(in: .whitespaces)
        if t.isEmpty { return nil }
        if t == "listen" { return .listen(defaultListenPort) }
        let scheme = ["udpout://", "udpin://", "tcpout://"].first { t.hasPrefix($0) }
        let rest = scheme.map { String(t.dropFirst($0.count)) } ?? t
        guard let colon = rest.lastIndex(of: ":") else { return nil }
        let hostPart = String(rest[rest.startIndex..<colon])
        if hostPart.isEmpty { return nil }
        guard let port = Int(rest[rest.index(after: colon)...]), (1...65535).contains(port) else { return nil }
        if scheme == "udpin://" { return .listen(port) }
        if scheme == "tcpout://" { return .tcpOut(hostPart, port) }
        if hostPart == "listen" && scheme == nil { return .listen(port) }
        var host = hostPart
        if host.hasPrefix("[") { host.removeFirst() }
        if host.hasSuffix("]") { host.removeLast() }
        return .host(host, port)
    }
}
