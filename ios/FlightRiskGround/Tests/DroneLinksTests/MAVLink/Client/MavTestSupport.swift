import Foundation
import XCTest
@testable import DroneLinks

/// Fixture access and message building shared by the MAVLink client tests.
enum MavFx {
    static let transcripts: [String: Any] = {
        let data = try! MissionFixturesDroneLinks.data("mavlink_transcripts.json")
        return try! JSONSerialization.jsonObject(with: data) as! [String: Any]
    }()

    static func layout(_ name: String) -> MAVLinkLayout { MAVLinkCodec.layoutsByName[name]! }

    private static func floatValue(_ any: Any, bits: String?) -> Float {
        if let bits { return Float(bitPattern: UInt32(bits, radix: 16)!) }
        if let s = any as? String, s == "NaN" { return Float.nan }
        return Float((any as! NSNumber).doubleValue)
    }

    /// Builds typed values from JSON fields, using float_bits for exact float bits when given.
    static func message(_ name: String, fields: [String: Any], floatBits: [String: String] = [:]) -> MAVLinkMessage {
        var out: [String: MAVLinkValue] = [:]
        for f in layout(name).fields {
            guard let raw = fields[f.name] else { continue }
            if f.count == 0 {
                out[f.name] = f.kind == .f32
                    ? .float(floatValue(raw, bits: floatBits[f.name]))
                    : .int((raw as! NSNumber).int64Value)
            } else if f.kind == .char {
                out[f.name] = .string(raw as! String)
            } else if f.kind == .f32 {
                out[f.name] = .floats((raw as! [Any]).map { floatValue($0, bits: nil) })
            } else {
                out[f.name] = .ints((raw as! [NSNumber]).map(\.int64Value))
            }
        }
        return MAVLinkMessage(name, out)
    }

    static func encode(_ message: MAVLinkMessage, sysid: Int = 1, compid: Int = 1, seq: Int) -> Data {
        MAVLinkCodec.encode(message, systemID: UInt8(sysid), componentID: UInt8(compid), sequence: UInt8(seq & 0xFF))!
    }

    /// True for a field value that is zero, empty or a list of zeros (NaN floats are not zero).
    static func isZero(_ v: MAVLinkValue?) -> Bool {
        switch v {
        case nil: return true
        case let .int(i)?: return i == 0
        case let .float(f)?: return f.bitPattern == 0
        case let .string(s)?: return s.isEmpty
        case let .ints(a)?: return a.allSatisfy { $0 == 0 }
        case let .floats(a)?: return a.allSatisfy { $0.bitPattern == 0 }
        }
    }

    /// Equality of two field values, where any NaN float equals any other.
    static func same(_ a: MAVLinkValue?, _ b: MAVLinkValue?) -> Bool {
        switch (a, b) {
        case let (.float(x)?, .float(y)?): return x.isNaN ? y.isNaN : x.bitPattern == y.bitPattern
        case let (.floats(x)?, .floats(y)?):
            return x.count == y.count && zip(x, y).allSatisfy { same(.float($0), .float($1)) }
        default: return a == b
        }
    }

    /// Compares a JSON expectation with a value of the result or snapshot.
    static func jsonSame(_ expected: Any, _ actual: Any?) -> Bool {
        if expected is NSNull { return actual == nil }
        guard let actual else { return false }
        if let list = expected as? [Any] {
            guard let a = actual as? [Any], a.count == list.count else { return false }
            return zip(list, a).allSatisfy { jsonSame($0, $1) }
        }
        if let dict = expected as? [String: Any] {
            guard let a = actual as? [String: Any] else { return false }
            return dict.allSatisfy { jsonSame($1, a[$0]) }
        }
        if let number = expected as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return (actual as? Bool) == number.boolValue }
            if let b = actual as? Bool { return b == number.boolValue }
            if let i = actual as? Int { return number.doubleValue == Double(i) }
            if let i = actual as? Int64 { return number.doubleValue == Double(i) }
            if let d = actual as? Double { return number.doubleValue == d }
            return false
        }
        if let s = expected as? String { return (actual as? String) == s }
        return false
    }
}

/// A virtual time for one test: the milliseconds the engine is told.
final class MavRig {
    var sent: [MAVLinkFrame] = []
    var links: [Bool] = []
    var t: Int64 = 0
    private var seq = 0
    let autopilot: Autopilot
    private(set) var engine: MavlinkEngine!

    init(_ autopilot: Autopilot = .ardupilot, listen: Bool = false) {
        self.autopilot = autopilot
        engine = MavlinkEngine(
            droneId: "d1", listenMode: listen,
            transmit: { [unowned self] data in self.sent += MAVLinkCodec.decodeAll(data) },
            linkListener: { [unowned self] up in self.links.append(up) })
    }

    func vehicle(_ name: String, _ fields: [String: Any]) {
        engine.onDatagram(MavFx.encode(MavFx.message(name, fields: fields), seq: seq), now: t)
        seq += 1
    }

    func connect(customMode: Int = 3) {
        engine.connect(now: t)
        vehicle("HEARTBEAT", ["type": 2, "autopilot": autopilot.id, "base_mode": 81, "custom_mode": customMode, "system_status": 3, "mavlink_version": 3])
        sent.removeAll()
    }

    func ack(_ command: Int, _ result: Int = 0) {
        vehicle("COMMAND_ACK", ["command": command, "result": result, "target_system": 255, "target_component": 190])
    }

    var commands: [Int] {
        sent.filter { $0.message.name == "COMMAND_LONG" }.map { Int($0.message.int("command")!) }
    }

    func at(_ time: Int64) {
        t = time
        engine.advance(now: time)
    }
}

extension MavOutcome {
    var isOk: Bool { if case .ok = self { return true } else { return false } }
    var refusedReason: String? { if case let .refused(r, _) = self { return r } else { return nil } }
    var refusedDetails: [String: MavDetail]? { if case let .refused(_, d) = self { return d } else { return nil } }
    var isTimeout: Bool { if case .timeout = self { return true } else { return false } }
}
