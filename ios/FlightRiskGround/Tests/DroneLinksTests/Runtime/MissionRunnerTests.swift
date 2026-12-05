import Darwin
import Foundation
import MissionCore
import Network
import XCTest
@testable import DroneLinks

private final class Bag<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [T] = []
    func add(_ item: T) { lock.lock(); items.append(item); lock.unlock() }
    var all: [T] { lock.lock(); defer { lock.unlock() }; return items }
}

/// Sends Tello state packets with a battery level the test sets, to a loopback port.
private final class StatePump: @unchecked Sendable {
    private let lock = NSLock()
    private var bat = 90
    private var running = true
    private let fd = socket(AF_INET, SOCK_DGRAM, 0)

    var battery: Int {
        get { lock.lock(); defer { lock.unlock() }; return bat }
        set { lock.lock(); bat = newValue; lock.unlock() }
    }

    init(port: Int) {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(port).bigEndian
        inet_pton(AF_INET, MissionFixturesDroneLinks.requireLoopback("127.0.0.1"), &addr.sin_addr)
        let target = addr
        let socketFd = fd
        Thread.detachNewThread { [self] in
            while isRunning {
                let text = "mid:-1;x:0;y:0;z:0;pitch:0;roll:0;yaw:0;vgx:0;vgy:0;vgz:0;templ:60;temph:62;" +
                    "tof:88;h:80;bat:\(battery);baro:1.0;time:0;agx:0.0;agy:0.0;agz:-1000.0;"
                var a = target
                withUnsafePointer(to: &a) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        _ = sendto(socketFd, Array(text.utf8), text.utf8.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
                Thread.sleep(forTimeInterval: 0.05)
            }
        }
    }

    private var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return running }

    func stop() {
        lock.lock(); running = false; lock.unlock()
        Thread.sleep(forTimeInterval: 0.1)
        Darwin.close(fd)
    }
}

/// Whole missions through `MissionRunner` against the loopback fakes (plan section 6.5, task S7). Every transport is
/// loopback only; nothing here touches a drone.
final class MissionRunnerTests: XCTestCase {
    private var runner: MissionRunner!
    private var store: MissionLogStore!
    private var root: URL!
    private let nals = Bag<String>()
    private var closers: [() -> Void] = []
    private var pipeline: InMemoryDiagPipeline!

    private var fastTello: TelloParams {
        var p = TelloParams()
        p.takeoffLateMs = 1_000
        p.takeoffReplyTimeoutMs = 1_500
        p.commandReplyTimeoutMs = 600
        p.settleTimeoutMs = 2_000
        p.refusalHoldMs = 50
        p.keepaliveIntervalMs = 300
        p.linkLossMs = 400
        return p
    }

    override func setUp() {
        pipeline = InMemoryDiagPipeline()
        Diag.install(pipeline: pipeline, config: DiagConfig(app: "test"), threshold: .debug)
        root = FileManager.default.temporaryDirectory.appendingPathComponent("runner-\(UUID().uuidString)")
        store = MissionLogStore(root: root)
        let bag = nals
        runner = MissionRunner(logStore: store, tickMs: 20, networkParameters: { NWParameters.udp }, video: { id, _, _ in bag.add(id) })
    }

    override func tearDown() {
        let r = runner!
        let done = expectation(description: "closed")
        Task { await r.close(); done.fulfill() }
        wait(for: [done], timeout: 5)
        closers.reversed().forEach { $0() }
        try? FileManager.default.removeItem(at: root)
        Diag.uninstall()
    }

    private func wait(_ what: String, timeoutMs: Int = 15_000, _ cond: () async -> Bool) async {
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000)
        while Date() < deadline {
            if await cond() { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        let state = await runner.state
        let text = "\(state.phase) " + state.drones.map { "\($0.id)=\($0.state.label)\($0.problems)" }.joined(separator: ", ")
        XCTFail("Timed out waiting for \(what); \(text)")
    }

    private func drone(_ id: String) async -> MissionDrone? { await runner.state.drone(id) }

    private func logKinds() async -> [String] {
        await runner.flushLog()
        return store.files().flatMap { file in
            ((try? String(contentsOf: file.url, encoding: .utf8)) ?? "").split(separator: "\n").compactMap { line -> String? in
                guard let data = line.data(using: .utf8), let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
                return o["kind"] as? String
            }
        }
    }

    private func logLines(_ kind: String) async -> [[String: Any]] {
        await runner.flushLog()
        return store.files().flatMap { file in
            ((try? String(contentsOf: file.url, encoding: .utf8)) ?? "").split(separator: "\n").compactMap { line -> [String: Any]? in
                guard let data = line.data(using: .utf8), let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
                return (o["kind"] as? String) == kind ? o : nil
            }
        }
    }

    // MARK: Tello

    private let telloVideo: [UInt8] = [0, 0, 0, 1, 0x65, 1, 2, 3]

    private func startTello(_ tello: LoopbackTello, id: String = "t1", video: Bool = true) async {
        let ok = await runner.addTello(
            id: id, config: TelloConfig(host: tello.host, commandPort: tello.commandPort, statePort: 0, videoPort: 0),
            params: fastTello, settlePollMs: 10)
        XCTAssertTrue(ok, "tello connected")
        tello.streamStateTo(await runner.telloStatePort(id), intervalMs: 60)
        if video {
            let port = await runner.telloVideoPort(id)
            tello.sendVideo(to: port, telloVideo)
            tello.sendVideo(to: port, telloVideo)
            await wait("video") { await self.runner.liveVideoDrones() > 0 }
        }
    }

    private func telloPlan() throws -> MissionPlan {
        try MissionPlanner.plan(MissionPlanRequest(profile: PhoneParams.profileTello, droneIds: ["t1"], altitudeLimitCm: 1000))
    }

    private func setup(capOn: Bool = true, capAck: Bool = false) -> MissionSetup {
        MissionSetup(mission: UUID().uuidString, altitudeLimitCm: 1000, capOn: capOn, capAck: capAck, takeoffStaggerMs: 100)
    }

    private func readyTello(_ tello: LoopbackTello) async throws {
        await startTello(tello)
        await wait("first state packet") { await self.drone("t1")?.snapshot.batteryPct != nil }
        let planned = try await runner.plan(telloPlan(), setup: setup())
        XCTAssertTrue(planned.accepted)
        await runner.check()
        await wait("ready") { await self.runner.state.phase == .ready }
    }

    func testOneTelloFliesItsLanesReturnsAndLands() async throws {
        let tello = LoopbackTello(); closers.append { tello.close() }
        try await readyTello(tello)
        let refusal = await runner.fly(targetSet: true)
        XCTAssertNil(refusal)
        await wait("done", timeoutMs: 30_000) { await self.runner.state.phase == .done }
        let sent = tello.received.filter { $0 != "command" && !$0.hasPrefix("rc") && $0 != "streamon" }
        XCTAssertEqual(sent.first, "takeoff")
        XCTAssertEqual(sent.last, "land")
        XCTAssertTrue(sent.contains { $0.hasPrefix("forward") || $0.hasPrefix("right") }, "\(sent)")
        let allowed: Set<String> = ["up", "down", "forward", "back", "left", "right", "land"]
        XCTAssertTrue(sent.dropFirst().allSatisfy { allowed.contains(String($0.split(separator: " ")[0])) }, "\(sent)")
        let kinds = await logKinds()
        for kind in ["plan", "takeoff", "land", "done"] { XCTAssertTrue(kinds.contains(kind), "\(kind) in \(kinds)") }
    }

    func testLogCommandsGoThroughTheStoreWithOneLinePerEntryInOrder() async throws {
        let tello = LoopbackTello(); closers.append { tello.close() }
        try await readyTello(tello)
        _ = await runner.fly(targetSet: true)
        await wait("done", timeoutMs: 30_000) { await self.runner.state.phase == .done }
        await runner.flushLog()
        let files = store.files()
        XCTAssertEqual(files.count, 1)
        let lines = try String(contentsOf: files[0].url, encoding: .utf8).split(separator: "\n")
        let seqs = lines.compactMap { line -> Int? in
            (try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])?["seq"] as? Int
        }
        XCTAssertEqual(seqs, Array(0..<lines.count))
        XCTAssertTrue(files[0].url.lastPathComponent.hasSuffix(".jsonl"))
    }

    func testFlyNeedsLiveVideo() async throws {
        let tello = LoopbackTello(); closers.append { tello.close() }
        await startTello(tello, video: false)
        await wait("first state packet") { await self.drone("t1")?.snapshot.batteryPct != nil }
        _ = try await runner.plan(telloPlan(), setup: setup())
        await runner.check()
        await wait("ready") { await self.runner.state.phase == .ready }
        let problem = await runner.fly(targetSet: true)
        XCTAssertEqual(problem, .noLiveVideo)
        XCTAssertFalse(tello.received.contains("takeoff"))
    }

    func testTheTelloAnnouncesItsLinkKind() async throws {
        let tello = LoopbackTello(); closers.append { tello.close() }
        await startTello(tello)
        let kind = await drone("t1")?.kind
        XCTAssertEqual(kind, LinkKind.tello)
        let enabled = await runner.landAllEnabled
        XCTAssertTrue(enabled, "a control link enables Land all before any plan")
    }

    func testLandAllLandsATelloInFlight() async throws {
        let tello = LoopbackTello(); closers.append { tello.close() }
        try await readyTello(tello)
        _ = await runner.fly(targetSet: true)
        await wait("takeoff sent") { tello.received.contains("takeoff") }
        await runner.landAll()
        await wait("land") { tello.received.contains("land") }
        await wait("landed") {
            let phase = await self.runner.state.phase
            let state = await self.drone("t1")?.state
            return phase == .done || state == .landed
        }
        let results = await runner.landResults
        XCTAssertEqual(results["t1"], .acknowledged)
        let at = tello.received.count
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(tello.received.dropFirst(at).allSatisfy { !($0.hasPrefix("forward") || $0.hasPrefix("right") || $0 == "takeoff") })
    }

    func testAppStopLandsATelloInFlightAndWaitsForTheAnswer() async throws {
        let tello = LoopbackTello(); closers.append { tello.close() }
        try await readyTello(tello)
        _ = await runner.fly(targetSet: true)
        await wait("takeoff sent") { tello.received.contains("takeoff") }
        await wait("airborne") { await self.drone("t1")?.state.isInFlight == true }
        let unanswered = await runner.appStopAndWait(timeoutMs: 5_000)
        XCTAssertEqual(unanswered, [])
        XCTAssertTrue(tello.received.contains("land"))
        let results = await runner.landResults
        XCTAssertEqual(results["t1"], .acknowledged, "the wait returns on the answer, not on a fixed delay")
    }

    func testAppStopWaitIsBoundedWhenTheTelloNeverAnswers() async throws {
        let tello = LoopbackTello(); closers.append { tello.close() }
        try await readyTello(tello)
        // Set before flying: if the mission's own land went out under the answering handler, its ack would leave nothing unanswered.
        tello.handler = { text in text == "land" ? TelloReply(nil) : TelloReply("ok") }
        _ = await runner.fly(targetSet: true)
        await wait("airborne") { await self.drone("t1")?.state.isInFlight == true }
        let started = Date()
        let unanswered = await runner.appStopAndWait(timeoutMs: 300)
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertEqual(unanswered, ["t1"])
        XCTAssertLessThan(elapsed, 2.0)
        // The land packet travels over loopback UDP and is read asynchronously, so wait for it before asserting.
        await wait("land packet") { tello.received.contains("land") }
        XCTAssertTrue(tello.received.contains("land"))
    }

    func testATelloThatReportsNoTemperatureIsNotClearedToTakeOff() async throws {
        let tello = LoopbackTello(); closers.append { tello.close() }
        tello.tempHigh = nil
        await startTello(tello)
        await wait("first state packet") { await self.drone("t1")?.snapshot.batteryPct != nil }
        _ = try await runner.plan(telloPlan(), setup: setup())
        await runner.check()
        await wait("problem") { await self.runner.problems["t1"]?.isEmpty == false }
        let problems = await runner.problems["t1"] ?? []
        XCTAssertTrue(problems.contains(.temperatureUnknown), "\(problems)")
        let phase = await runner.state.phase
        XCTAssertNotEqual(phase, .ready)
        XCTAssertFalse(tello.received.contains("takeoff"))
    }

    func testAHotTelloIsRefusedFromItsReportedTemperature() async throws {
        let tello = LoopbackTello(); closers.append { tello.close() }
        tello.tempHigh = 95
        await startTello(tello)
        await wait("first state packet") { await self.drone("t1")?.snapshot.batteryPct != nil }
        _ = try await runner.plan(telloPlan(), setup: setup())
        await runner.check()
        await wait("problem") { await self.runner.problems["t1"]?.isEmpty == false }
        let problems = await runner.problems["t1"] ?? []
        XCTAssertEqual(problems, [.tooHot])
    }

    func testLandAllIsEnabledWithoutAPlanOrSearchAndReachesEveryDrone() async throws {
        let a = LoopbackTello(); let b = LoopbackTello()
        closers.append { a.close(); b.close() }
        await startTello(a, id: "t1")
        await startTello(b, id: "t2")
        let enabled = await runner.landAllEnabled
        XCTAssertTrue(enabled)
        await runner.landAll()
        await wait("both land") { a.received.contains("land") && b.received.contains("land") }
        await wait("results") { Set(await self.runner.landResults.keys) == ["t1", "t2"] }
        let phase = await runner.state.phase
        XCTAssertEqual(phase, .landingAll)
    }

    func testALostTelloLinkIsMarkedLostAndLandIsKeptSending() async throws {
        let tello = LoopbackTello(); closers.append { tello.close() }
        try await readyTello(tello)
        _ = await runner.fly(targetSet: true)
        await wait("takeoff sent") { tello.received.contains("takeoff") }
        tello.streamState = false
        tello.handler = { _ in TelloReply(nil) }
        await wait("lost") { if case .lost? = await self.drone("t1")?.state { return true } else { return false } }
        await wait("land retried") { tello.received.filter { $0 == "land" }.count >= 1 }
    }

    func testALowBatteryReturnsAndACriticalOneLands() async throws {
        let tello = LoopbackTello(); closers.append { tello.close() }
        tello.streamState = false
        await startTello(tello)
        let pump = StatePump(port: await runner.telloStatePort("t1"))
        closers.append { pump.stop() }
        await wait("first state packet") { await self.drone("t1")?.snapshot.batteryPct != nil }
        _ = try await runner.plan(telloPlan(), setup: setup())
        await runner.check()
        await wait("ready") { await self.runner.state.phase == .ready }
        _ = await runner.fly(targetSet: true)
        await wait("airborne") { await self.drone("t1")?.snapshot.airborne == true }
        pump.battery = 20
        await wait("return") {
            let s = await self.drone("t1")?.state
            if case .returning? = s { return true }
            if case .landing? = s { return true }
            return s == .landed
        }
        pump.battery = 10
        await wait("land") { tello.received.contains("land") }
    }

    // MARK: Follow-ups: cap warning and return floor

    func testPlanRefusesACapOffWithoutTheWarning() async throws {
        let tello = LoopbackTello(); closers.append { tello.close() }
        await startTello(tello)
        let refused = try await runner.plan(telloPlan(), setup: setup(capOn: false, capAck: false))
        XCTAssertFalse(refused.accepted)
        XCTAssertEqual(refused.refusal, .capWarningPending)
        let phase = await runner.state.phase
        XCTAssertEqual(phase, .idle)
    }

    func testACapOffAfterTheWarningIsPlannedAndLogged() async throws {
        let tello = LoopbackTello(); closers.append { tello.close() }
        await startTello(tello)
        let planned = try await runner.plan(telloPlan(), setup: setup(capOn: false, capAck: true))
        XCTAssertTrue(planned.accepted)
        let state = await runner.state
        XCTAssertTrue(state.capAck)
        let lines = await logLines("cap_ack")
        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual((lines[0]["data"] as? [String: Any])?["text_version"] as? String, CapOffWarning.textVersion)
    }

    func testLoweringTheFloorNeedsConfirmationAndIsLoggedAndPlanned() async throws {
        let tello = LoopbackTello(); closers.append { tello.close() }
        await startTello(tello)
        _ = try await runner.plan(telloPlan(), setup: setup())
        var floor = await runner.floorPct(id: "t1")
        XCTAssertEqual(floor, 25)

        let ask = await runner.setFloor(id: "t1", pct: 20, confirmed: false)
        XCTAssertEqual(ask.change.result, .needsConfirmation)
        XCTAssertTrue(try XCTUnwrap(ask.confirmation).contains("20%"))
        floor = await runner.floorPct(id: "t1")
        XCTAssertEqual(floor, 25, "an unconfirmed lowering changes nothing")

        let done = await runner.setFloor(id: "t1", pct: 20, confirmed: true)
        XCTAssertEqual(done.change.result, .ok)
        floor = await runner.floorPct(id: "t1")
        XCTAssertEqual(floor, 20)
        let planned = await runner.state.drone("t1")?.plan?.floorPct
        XCTAssertEqual(planned, 20, "the reducer plans with the new floor")
        let lines = await logLines("floor_change")
        XCTAssertEqual(lines.count, 1)
        let data = lines[0]["data"] as? [String: Any]
        XCTAssertEqual(data?["from_pct"] as? Int, 25)
        XCTAssertEqual(data?["to_pct"] as? Int, 20)
    }

    func testTheFloorCannotGoToTheCriticalLevelOrBelow() async throws {
        let tello = LoopbackTello(); closers.append { tello.close() }
        await startTello(tello)
        _ = try await runner.plan(telloPlan(), setup: setup())
        for pct in [15, 5] {
            let d = await runner.setFloor(id: "t1", pct: pct, confirmed: true)
            XCTAssertEqual(d.change.result, .refused, "\(pct)")
        }
        let ok = await runner.setFloor(id: "t1", pct: 16, confirmed: true)
        XCTAssertEqual(ok.change.result, .ok)
        let floor = await runner.floorPct(id: "t1")
        XCTAssertEqual(floor, 16)
    }

    func testRaisingTheFloorNeedsNoConfirmationAndALoweredOneIsRememberedForTheNextPlan() async throws {
        let tello = LoopbackTello(); closers.append { tello.close() }
        await startTello(tello)
        _ = await runner.setFloor(id: "t1", pct: 18, confirmed: true)
        let raised = await runner.setFloor(id: "t1", pct: 40, confirmed: false)
        XCTAssertEqual(raised.change.result, .ok)
        _ = try await runner.plan(telloPlan(), setup: setup())
        let planned = await runner.state.drone("t1")?.plan?.floorPct
        XCTAssertEqual(planned, 40)
    }

    // MARK: Video

    func testTelloVideoReachesTheDecoderThroughTheStartCodeStrip() async throws {
        let frames = Bag<String>()
        let decoders = DroneVideoDecoders { id, _ in frames.add(id) }
        let types = Bag<UInt8>()
        let sink = decoders.sink
        let r = MissionRunner(logStore: nil, tickMs: 20, networkParameters: { NWParameters.udp }, video: { id, nal, at in
            types.add(nal[nal.startIndex] & 0x1F)
            sink(id, nal, at)
        })
        let tello = LoopbackTello(); closers.append { tello.close() }
        let ok = await r.addTello(
            id: "t1", config: TelloConfig(host: tello.host, commandPort: tello.commandPort, statePort: 0, videoPort: 0),
            params: fastTello, settlePollMs: 10)
        XCTAssertTrue(ok)
        let port = await r.telloVideoPort("t1")
        let file = MissionFixturesDroneLinks.directory.deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("e2e/fixtures/tello_testsrc2.h264")
        let bytes = Self.withFourByteStartCodes([UInt8](try Data(contentsOf: file)))
        XCTAssertGreaterThan(bytes.count, 100_000)
        var offset = 0
        var sent = 0
        while offset < bytes.count {
            let end = min(offset + 1400, bytes.count)
            tello.sendVideo(to: port, Array(bytes[offset..<end]))
            offset = end
            sent += 1
            // Pace the datagrams so the loopback socket buffer never drops one.
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        try await Task.sleep(nanoseconds: 500_000_000)
        decoders.flush()
        XCTAssertGreaterThan(frames.all.count, 10, "frames decoded; nal types \(types.all.prefix(20)) of \(types.all.count)")
        XCTAssertTrue(frames.all.allSatisfy { $0 == "t1" })
        await r.close()
    }

    /// The clip marks some units with a 3 byte start code; a Tello sends 4 byte ones, which the assembler splits on.
    private static func withFourByteStartCodes(_ bytes: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        var i = 0
        while i < bytes.count {
            if i + 3 <= bytes.count, bytes[i] == 0, bytes[i + 1] == 0, bytes[i + 2] == 1 {
                if out.suffix(1) != [0] { out.append(0) }
                out += [0, 0, 1]
                i += 3
            } else {
                out.append(bytes[i])
                i += 1
            }
        }
        return out
    }

    // MARK: MAVLink

    private struct Mav {
        let vehicle: LoopbackVehicle
        let server: UdpLoopbackServer
    }

    private func mav() -> Mav {
        let v = LoopbackVehicle(.px4)
        let params: [String: Double] = [
            "NAV_DLL_ACT": 2, "COM_DL_LOSS_T": 10, "COM_DLL_EXCEPT": 0, "GF_ACTION": 2, "GF_MAX_HOR_DIST": 2000,
            "GF_MAX_VER_DIST": 100, "COM_LOW_BAT_ACT": 2, "NAV_RCL_ACT": 2, "RTL_RETURN_ALT": 5, "MAV_SYS_ID": 1,
        ]
        for (name, value) in params { v.params[name] = (value, 6) }
        let server = UdpLoopbackServer(v)
        closers.append { server.close() }
        return Mav(vehicle: v, server: server)
    }

    private func fieldPlan(_ anchor: PlanAnchor) throws -> MissionPlan {
        try MissionPlanner.plan(MissionPlanRequest(
            profile: PhoneParams.profileGeneric, droneIds: ["m1", "m2"], altitudeLimitCm: 12_000, anchor: anchor,
            areaM: AreaM(widthM: 60, depthM: 40)))
    }

    private func rtp(_ seq: Int, _ nal: [UInt8]) -> Data {
        Data([0x80, 0xE0, UInt8(seq >> 8), UInt8(seq & 0xFF), 0, 0, 0, 1, 0, 0, 0, 1] + nal)
    }

    private func readyMav() async throws -> [Mav] {
        let anchor = try PlanAnchor(lat: 40.6894, lon: -111.731)
        let plan = try fieldPlan(anchor)
        let mavs = [mav(), mav()]
        for (index, m) in mavs.enumerated() {
            let d = plan.drones[index]
            let at = frameToLatLon(anchor, xCm: Double(d.homeXCm), yCm: Double(d.homeYCm))
            m.vehicle.home = (at.latE7, at.lonE7)
            m.vehicle.lat = at.latE7
            m.vehicle.lon = at.lonE7
            let transport = try XCTUnwrap(UdpMavTransport.host(MissionFixturesDroneLinks.requireLoopback("127.0.0.1"), port: m.server.port, parameters: .udp))
            let result = await runner.addMavlink(id: "m\(index + 1)", transport: transport, connectTimeoutMs: 10_000)
            XCTAssertTrue(result.isOk, "\(result)")
            let pump = Thread {
                while !Thread.current.isCancelled {
                    if m.vehicle.read({ m.vehicle.armed }) { m.vehicle.read { m.vehicle.relAltMm = 9_000 } }
                    m.server.pushTelemetry()
                    Thread.sleep(forTimeInterval: 0.2)
                }
            }
            pump.start()
            closers.append { pump.cancel() }
        }
        let started = await runner.startMavlinkVideo(id: "m1", port: 0)
        let videoPort = try XCTUnwrap(started)
        let sender = socket(AF_INET, SOCK_DGRAM, 0)
        defer { Darwin.close(sender) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(videoPort).bigEndian
        inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)
        for i in 0..<3 {
            let bytes = [UInt8](rtp(i, [0x65, 1, 2, 3]))
            withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    _ = sendto(sender, bytes, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        await wait("video") { await self.runner.liveVideoDrones() > 0 }
        await wait("telemetry") {
            let a = await self.drone("m1")?.snapshot.batteryPct, b = await self.drone("m2")?.snapshot.batteryPct
            return a != nil && b != nil
        }
        let planned = await runner.plan(plan, setup: MissionSetup(mission: UUID().uuidString, altitudeLimitCm: 12_000, takeoffStaggerMs: 100))
        XCTAssertTrue(planned.accepted)
        await runner.check()
        await wait("ready") { await self.runner.state.phase == .ready }
        return mavs
    }

    func testTwoMavlinkDronesUploadStartAndLandTogether() async throws {
        let mavs = try await readyMav()
        let refusal = await runner.fly(targetSet: true)
        XCTAssertNil(refusal)
        await wait("both armed and uploaded") {
            mavs.allSatisfy { m in m.vehicle.read { m.vehicle.armed && !m.vehicle.receivedItems.isEmpty } }
        }
        let kinds = await runner.state.drones.map(\.kind)
        XCTAssertEqual(kinds, [.mavlink, .mavlink])
        await runner.landAll()
        await wait("both landing") { mavs.allSatisfy { m in m.vehicle.read { m.vehicle.receivedCommands.contains(MavIds.cmdNavLand) } } }
        await wait("results") { Set(await self.runner.landResults.keys) == ["m1", "m2"] }
        await wait("acknowledged") { await self.runner.landResults.values.allSatisfy { $0 == .acknowledged } }
    }

    func testAMavlinkDroneThatVanishesIsMarkedLost() async throws {
        let mavs = try await readyMav()
        _ = await runner.fly(targetSet: true)
        await wait("airborne") { (await self.drone("m2")?.snapshot.altCm ?? 0) > 500 }
        mavs[1].server.close()
        await wait("lost", timeoutMs: 20_000) { if case .lost? = await self.drone("m2")?.state { return true } else { return false } }
        let m1 = await drone("m1")?.state
        if case .lost? = m1 { XCTFail("m1 is still linked") }
    }
}
