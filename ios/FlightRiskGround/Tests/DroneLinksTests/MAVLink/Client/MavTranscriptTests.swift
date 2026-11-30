import Foundation
import XCTest
@testable import DroneLinks

/// Runs every case of tests/fixtures/mission_core/mavlink_transcripts.json against the engine on a virtual clock:
/// the scripted vehicle's frames go in at their times, every frame the engine sends must match the next scripted
/// phone step, and the operation must end as the transcript says.
final class MavTranscriptTests: XCTestCase {
    private struct Sent {
        let t: Int64
        let frame: MAVLinkFrame
    }

    private final class Run {
        let id: String
        let spec: [String: Any]
        var sent: [Sent] = []
        var clock: Int64 = 0
        var engine: MavlinkEngine!
        var failures: [String] = []

        init(spec: [String: Any]) {
            self.spec = spec
            self.id = spec["id"] as! String
        }

        func check(_ ok: @autoclosure () -> Bool, _ message: @autoclosure () -> String) {
            if !ok() { failures.append("\(id): \(message())") }
        }
    }

    private let timing = MavFx.transcripts["timing"] as! [String: Any]
    private var tolerance: Int64 { (timing["tolerance_ms"] as! NSNumber).int64Value }

    private func ms(_ o: [String: Any], _ key: String) -> Int64 { (o[key] as! NSNumber).int64Value }

    func testEveryTranscriptPasses() throws {
        let cases = MavFx.transcripts["transcripts"] as! [[String: Any]]
        XCTAssertEqual(cases.count, 72)
        var failures: [String] = []
        for spec in cases { failures += run(spec) }
        XCTAssertTrue(failures.isEmpty, "\(failures.count) transcript failures:\n" + failures.prefix(40).joined(separator: "\n"))
    }

    private func engineFor(_ r: Run, listen: Bool) -> MavlinkEngine {
        var config = MavConfig()
        config.tries = (timing["tries"] as! NSNumber).intValue
        config.retryMs = ms(timing, "retry_ms")
        config.heartbeatMs = ms(timing, "heartbeat_ms")
        config.linkLossMs = ms(timing, "link_loss_ms")
        config.missionIdleMs = ms(timing, "mission_idle_ms")
        return MavlinkEngine(
            droneId: "d1", listenMode: listen,
            transmit: { [unowned r] data in
                for f in MAVLinkCodec.decodeAll(data) { r.sent.append(Sent(t: r.clock, frame: f)) }
            },
            config: config)
    }

    private func vehicleBytes(_ r: Run, _ step: [String: Any], seq: Int) -> Data {
        let src = step["src"] as? [String: Any]
        let vehicle = r.spec["vehicle"] as! [String: Any]
        let sys = ((src?["sysid"] ?? vehicle["sysid"]) as! NSNumber).intValue
        let comp = ((src?["compid"] ?? vehicle["compid"]) as! NSNumber).intValue
        let message = MavFx.message(step["msg"] as! String, fields: step["fields"] as! [String: Any])
        return MavFx.encode(message, sysid: sys, compid: comp, seq: seq)
    }

    private func items(_ args: [String: Any]) -> [MavMissionItem] {
        (args["items"] as! [[String: Any]]).map { o in
            func i(_ k: String) -> Int { (o[k] as! NSNumber).intValue }
            switch o["kind"] as! String {
            case "takeoff": return .takeoff(latE7: i("lat_e7"), lonE7: i("lon_e7"), altCm: i("alt_cm"))
            case "waypoint": return .waypoint(latE7: i("lat_e7"), lonE7: i("lon_e7"), altCm: i("alt_cm"))
            case "speed": return .speed(cmPerS: i("cm_s"))
            case "return": return .return
            default: fatalError("unknown item kind")
            }
        }
    }

    /// An operation of any result type, reduced to what the checks need.
    private struct Started {
        let doneAtMs: () -> Int64
        let result: () -> (outcome: String, data: [String: Any?], reason: String?)?
    }

    private func started<T>(_ op: MavOp<T>, data: @escaping (T) -> [String: Any?]) -> Started {
        Started(doneAtMs: { op.doneAtMs }, result: {
            guard let result = op.result else { return nil }
            switch result {
            case let .ok(v): return ("ok", data(v), nil)
            case let .refused(reason, details):
                var d: [String: Any?] = [:]
                for (k, v) in details {
                    switch v {
                    case let .int(i): d[k] = i
                    case let .string(s): d[k] = s
                    }
                }
                return ("refused", d, reason)
            case .timeout: return ("timeout", [:], nil)
            }
        })
    }

    private func startOp(_ r: Run) -> Started? {
        let op = r.spec["op"] as! [String: Any]
        let args = op["args"] as! [String: Any]
        let e = r.engine!
        switch op["name"] as! String {
        case "connect": return started(e.connect(now: 0)) { ["sysid": $0.sysid, "compid": $0.compid, "autopilot": $0.autopilot.wire, "mav_type": $0.mavType] }
        case "request_streams": return started(e.requestStreams(now: 0)) { ["accepted": $0.accepted, "refused": $0.refused] }
        case "request_home": return started(e.requestHome(now: 0)) { ["lat_e7": $0.latE7, "lon_e7": $0.lonE7, "alt_mm": $0.altMm] }
        case "read_version":
            return started(e.readVersion(now: 0)) {
                ["flight_sw_version": $0.version, "release_type": $0.releaseType, "capabilities": $0.capabilities]
            }
        case "return_home": return started(e.returnHome(now: 0)) { _ in [:] }
        case "hold": return started(e.hold(now: 0)) { _ in [:] }
        case "resume": return started(e.resume(now: 0)) { _ in [:] }
        case "land": return started(e.land(now: 0)) { _ in [:] }
        case "start": return started(e.start(now: 0)) { _ in [:] }
        case "read_param":
            return started(e.readParam((args["names"] as! [String]), now: 0)) { ["name": $0.name, "value": $0.value, "type": $0.type] }
        case "upload_mission":
            let home = args["home"] as! [String: Any]
            let point = HomePoint(latE7: (home["lat_e7"] as! NSNumber).intValue, lonE7: (home["lon_e7"] as! NSNumber).intValue)
            return started(e.uploadMission(items(args), home: point, now: 0)) { _ in [:] }
        case "observe": return nil
        default: fatalError("unknown op")
        }
    }

    private func run(_ spec: [String: Any]) -> [String] {
        let r = Run(spec: spec)
        let op = spec["op"] as! [String: Any]
        let isConnect = (op["name"] as! String) == "connect"
        let setup = spec["setup"] as! [String: Any]
        let listen = isConnect && ((op["args"] as! [String: Any])["transport"] as? String) == "listen"
        r.engine = engineFor(r, listen: listen)
        var seq = 0

        if (setup["connected"] as? Bool) == true {
            r.clock = -500
            r.engine.connect(now: r.clock)
            r.clock = -499
            let hb: [String: Any] = ["msg": "HEARTBEAT", "fields": setup["heartbeat"] as Any]
            r.engine.onDatagram(vehicleBytes(r, hb, seq: seq), now: r.clock)
            seq += 1
            if let role = setup["commanded_role"] as? String { r.engine.forceCommandedRole(ModeRole(rawValue: role)!) }
            r.clock = 0
            r.engine.advance(now: 0)
            r.sent.removeAll()
        }

        r.clock = 0
        let running = startOp(r)

        // Scripted events: vehicle frames and queries, by time and then list order.
        let steps = spec["steps"] as! [[String: Any]]
        let events = steps.enumerated()
            .filter { ($0.element["from"] as? String) == "vehicle" || $0.element["query"] != nil }
            .sorted { (ms($0.element, "t"), $0.offset) < (ms($1.element, "t"), $1.offset) }
            .map(\.element)
        let end = ms(spec, "end_ms")
        var next = 0
        var guardCount = 0
        while guardCount < 100_000 {
            guardCount += 1
            let scripted = next < events.count ? ms(events[next], "t") : nil
            let due = r.engine.nextDeadline()
            guard let t = [scripted, due].compactMap({ $0 }).min() else { break }
            if t > end { break }
            r.clock = max(r.clock, t)
            r.engine.advance(now: r.clock)
            while next < events.count && ms(events[next], "t") == t {
                let e = events[next]
                next += 1
                if e["query"] != nil {
                    query(r, e)
                } else {
                    r.engine.onDatagram(vehicleBytes(r, e, seq: seq), now: r.clock)
                    seq += 1
                }
            }
        }

        checkPhoneSteps(r, steps)
        if let expected = spec["result"] as? [String: Any] {
            if let running { checkResult(r, running, expected) } else { r.failures.append("\(r.id): no operation") }
        } else {
            r.check(running == nil, "observe-only transcript has an operation")
        }
        return r.failures
    }

    private func checkPhoneSteps(_ r: Run, _ steps: [[String: Any]]) {
        let ignoreHeartbeats = (r.spec["heartbeats"] as? String) != "match"
        let expected = steps.filter { ($0["from"] as? String) == "phone" }
        let actual = r.sent.filter { !(ignoreHeartbeats && $0.frame.message.name == "HEARTBEAT") }
        for i in 0..<max(expected.count, actual.count) {
            guard i < expected.count, i < actual.count else {
                let want = i < expected.count ? "\(expected[i]["msg"] ?? "?") at \(expected[i]["t"] ?? "?")" : "nothing"
                let got = i < actual.count ? "\(actual[i].frame.message.name) at \(actual[i].t)" : "nothing"
                r.failures.append("\(r.id): phone message \(i): expected \(want) but the client sent \(got)")
                return
            }
            let want = expected[i]
            let got = actual[i]
            let name = want["msg"] as! String
            r.check(got.frame.message.name == name, "phone message \(i) type \(got.frame.message.name), expected \(name)")
            let at = ms(want, "t")
            r.check(abs(got.t - at) <= tolerance, "phone message \(i) at \(got.t), expected \(at)")
            r.check(got.frame.systemID == 255, "phone message \(i) sysid \(got.frame.systemID)")
            r.check(got.frame.componentID == 190, "phone message \(i) compid \(got.frame.componentID)")
            guard got.frame.message.name == name else { continue }
            let fields = want["fields"] as! [String: Any]
            let wanted = MavFx.message(name, fields: fields)
            for f in MavFx.layout(name).fields {
                let value = got.frame.message.fields[f.name]
                if fields[f.name] == nil {
                    r.check(MavFx.isZero(value), "phone message \(i) \(f.name) should be zero but is \(String(describing: value))")
                } else {
                    r.check(MavFx.same(wanted.fields[f.name], value), "phone message \(i) \(f.name): expected \(String(describing: wanted.fields[f.name])), got \(String(describing: value))")
                }
            }
        }
    }

    private func checkResult(_ r: Run, _ op: Started, _ expected: [String: Any]) {
        let outcome = expected["outcome"] as! String
        guard let result = op.result() else {
            r.failures.append("\(r.id): operation did not finish (expected \(outcome))")
            return
        }
        r.check(result.outcome == outcome, "outcome \(result.outcome), expected \(outcome)")
        r.check(abs(op.doneAtMs() - ms(expected, "t")) <= tolerance, "finished at \(op.doneAtMs()), expected \(expected["t"] ?? "?")")
        let want = expected["data"] as! [String: Any]
        var got = result.data
        if want["reason"] != nil, let reason = result.reason { got["reason"] = reason }
        r.check(Set(want.keys) == Set(got.keys), "result data keys \(want.keys.sorted()) vs \(got.keys.sorted())")
        for (k, v) in want { r.check(MavFx.jsonSame(v, got[k] ?? nil), "result \(k): expected \(v), got \(String(describing: got[k] ?? nil))") }
    }

    private func query(_ r: Run, _ step: [String: Any]) {
        let at = ms(step, "t")
        switch step["query"] as! String {
        case "snapshot":
            let snap = r.engine.snapshot(now: at)
            for (key, want) in step["expect"] as! [String: Any] {
                let got = snapshotValue(snap, key)
                r.check(MavFx.jsonSame(want, got), "snapshot at \(at): \(key) expected \(want), got \(String(describing: got))")
            }
        case "statustext":
            let got = r.engine.statusTexts.map { ["severity": $0.severity, "text": $0.text] as [String: Any] }
            let want = step["expect"] as! [[String: Any]]
            r.check(want.count == got.count, "statustext at \(at): \(want.count) expected, \(got.count) received")
            for (i, w) in want.enumerated() where i < got.count {
                for (k, v) in w { r.check(MavFx.jsonSame(v, got[i][k]), "statustext \(i) \(k)") }
            }
        default: fatalError("unknown query")
        }
    }

    private func snapshotValue(_ s: MavSnapshot, _ key: String) -> Any? {
        switch key {
        case "link_up": return s.linkUp
        case "control_link": return s.controlLink
        case "sysid": return s.sysid
        case "compid": return s.compid
        case "autopilot": return s.autopilot?.wire
        case "armed": return s.armed
        case "mode": return s.mode
        case "role": return s.role?.wire
        case "commanded": return s.commanded
        case "lat_e7": return s.latE7
        case "lon_e7": return s.lonE7
        case "rel_alt_mm": return s.relAltMm
        case "heading_cdeg": return s.headingCdeg
        case "position_at_ms": return s.positionAtMs
        case "battery_pct": return s.batteryPct
        case "battery_at_ms": return s.batteryAtMs
        case "voltage_mv": return s.voltageMv
        case "gps_fix": return s.gpsFix
        case "satellites": return s.satellites
        case "gps_at_ms": return s.gpsAtMs
        case "landed": return s.landed
        case "landed_at_ms": return s.landedAtMs
        case "mission_item": return s.missionItem
        case "home": return s.home.map { ["lat_e7": $0.latE7, "lon_e7": $0.lonE7, "alt_mm": $0.altMm] as [String: Any] }
        default: fatalError("unknown snapshot key \(key)")
        }
    }
}
