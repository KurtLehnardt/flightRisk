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
    func clear() { lock.lock(); items = []; lock.unlock() }
}

final class TelloAdapterTests: XCTestCase {
    private var tello: LoopbackTello!
    private let events = Bag<Event>()
    private let opened = Bag<Int>()
    private var pipeline: InMemoryDiagPipeline!
    private var sut: TelloAdapter?

    private var fast: TelloParams {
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
        tello = LoopbackTello()
        pipeline = InMemoryDiagPipeline()
        Diag.install(pipeline: pipeline, config: DiagConfig(app: "test"), threshold: .debug)
    }

    override func tearDown() {
        sut?.close()
        sut = nil
        tello.close()
        Diag.uninstall()
    }

    private func adapter(_ params: TelloParams? = nil) -> TelloAdapter {
        let bag = opened
        let a = TelloAdapter(
            id: "t1",
            config: TelloConfig(host: MissionFixturesDroneLinks.requireLoopback(tello.host), commandPort: tello.commandPort, statePort: 0, videoPort: 0),
            emit: { [events] in events.add($0) },
            params: params ?? fast,
            networkParameters: { bag.add(1); return NWParameters.udp },
            tickMs: 25,
            settlePollMs: 10
        )
        sut = a
        return a
    }

    private func connected(_ params: TelloParams? = nil) async -> TelloAdapter {
        let a = adapter(params)
        let ok = await a.connect()
        XCTAssertTrue(ok)
        tello.streamStateTo(a.localStatePort)
        return a
    }

    private func result(_ cmd: ResultCommand, timeoutMs: Int = 6_000) async -> CommandOutcome? {
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000)
        while Date() < deadline {
            for case let .commandResult(_, c, outcome) in events.all where c == cmd { return outcome }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("No \(cmd) result; events: \(events.all); received: \(tello.received)")
        return nil
    }

    private func await(_ what: String, timeoutMs: Int = 4_000, _ cond: () -> Bool) async {
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000)
        while Date() < deadline {
            if cond() { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Timed out waiting for \(what); received: \(tello.received)")
    }

    private func route(_ moves: (String, Int)..., ceiling: Int = 200) -> PlanRoute {
        PlanRoute(TelloMoves(moves.map { TelloMove($0.0, $0.1) }, ceilingCm: ceiling))
    }

    private var flown: [String] { tello.received.filter { $0 != "command" && !$0.hasPrefix("rc") } }

    func testConnectEntersSdkModeAndReportsTheLink() async {
        _ = await connected()
        XCTAssertEqual(tello.received.first, "command")
        await self.await("link up") { events.all.contains { if case .linkUp(_, let kind) = $0 { return kind == .tello }; return false } }
    }

    func testEveryChannelIsOpenedThroughTheNetworkSeam() async {
        let a = await connected()
        XCTAssertEqual(opened.all.count, 2)
        a.startVideo { _ in }
        XCTAssertEqual(opened.all.count, 3)
    }

    func testTakeoffSettlesThenMovesToTheSlot() async {
        tello.height = 70
        tello.tof = 75
        let a = await connected()
        a.submit(.lanes(id: "t1", route: route()))
        _ = await result(.lanes)
        a.submit(.takeoff(id: "t1", slotCm: 100))
        let outcome = await result(.takeoff)
        XCTAssertEqual(outcome, .ok)
        XCTAssertEqual(flown, ["takeoff", "up 30"])
        XCTAssertTrue(events.all.contains { if case .telemetry = $0 { return true }; return false })
    }

    func testALateTakeoffAcknowledgementLandsInsteadOfClimbing() async {
        tello.handler = { $0 == "takeoff" ? TelloReply("ok", delayMs: 1_200) : TelloReply("ok") }
        let a = await connected()
        a.submit(.lanes(id: "t1", route: route()))
        _ = await result(.lanes)
        a.submit(.takeoff(id: "t1", slotCm: 100))
        let outcome = await result(.takeoff)
        XCTAssertEqual(outcome, .refused)
        XCTAssertTrue(tello.received.contains("land"))
        XCTAssertTrue(tello.received.allSatisfy { !$0.hasPrefix("up") && !$0.hasPrefix("down") })
    }

    func testATransientRefusalOfTheSlotMoveIsRetriedOnce() async {
        tello.height = 70
        tello.tof = 75
        let refused = Bag<Int>()
        tello.handler = { command in
            if command == "up 30" && refused.all.isEmpty {
                refused.add(1)
                return TelloReply("error No valid imu")
            }
            return TelloReply("ok")
        }
        let a = await connected()
        a.submit(.lanes(id: "t1", route: route()))
        _ = await result(.lanes)
        a.submit(.takeoff(id: "t1", slotCm: 100))
        let outcome = await result(.takeoff)
        XCTAssertEqual(outcome, .ok)
        XCTAssertEqual(tello.commands(startingWith: "up").count, 2, "\(tello.received)")
        XCTAssertFalse(tello.received.contains("land"))
    }

    func testAnyOtherRefusalLandsAndEndsTheOperationRefused() async {
        tello.height = 70
        tello.tof = 75
        tello.handler = { $0.hasPrefix("up") ? TelloReply("error Motor stop") : TelloReply("ok") }
        let a = await connected()
        a.submit(.lanes(id: "t1", route: route()))
        _ = await result(.lanes)
        a.submit(.takeoff(id: "t1", slotCm: 100))
        let outcome = await result(.takeoff)
        XCTAssertEqual(outcome, .refused, "\(tello.received)")
        XCTAssertEqual(tello.commands(startingWith: "land").count, 1)
    }

    func testLanesAreFlownAndTheWayBackEndsWithALand() async {
        let a = await connected()
        a.submit(.lanes(id: "t1", route: route(("right", 100), ("forward", 200))))
        _ = await result(.lanes)
        a.submit(.takeoff(id: "t1", slotCm: 80))
        let takeoff = await result(.takeoff)
        XCTAssertEqual(takeoff, .ok)
        a.submit(.startLanes(id: "t1"))
        let lanes = await result(.startLanes)
        XCTAssertEqual(lanes, .ok)
        a.submit(.returnHome(id: "t1", cause: .lanesDone))
        let home = await result(.returnHome)
        XCTAssertEqual(home, .ok)
        XCTAssertEqual(flown, ["takeoff", "right 100", "forward 200", "left 100", "back 200", "land"])
    }

    func testABadRouteIsRefused() async {
        let a = await connected()
        a.submit(.lanes(id: "t1", route: route(("up", 10))))
        let outcome = await result(.lanes)
        XCTAssertEqual(outcome, .refused)
        XCTAssertTrue(flown.isEmpty)
    }

    func testHoldPausesAfterTheCurrentMoveAndResumeContinues() async {
        tello.handler = { $0.hasPrefix("forward") ? TelloReply("ok", delayMs: 150) : TelloReply("ok") }
        let a = await connected()
        a.submit(.lanes(id: "t1", route: route(("forward", 100), ("forward", 100), ("forward", 100))))
        _ = await result(.lanes)
        a.submit(.startLanes(id: "t1"))
        await self.await("first move") { !tello.commands(startingWith: "forward").isEmpty }
        a.submit(.hold(id: "t1"))
        try? await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertEqual(tello.commands(startingWith: "forward").count, 1)
        a.submit(.resume(id: "t1"))
        let outcome = await result(.startLanes)
        XCTAssertEqual(outcome, .ok)
        XCTAssertEqual(tello.commands(startingWith: "forward").count, 3)
    }

    func testLandTriesThreeTimesAndTheNextLandIsAbsorbed() async {
        let lands = Bag<Int>()
        tello.handler = { command in
            guard command == "land" else { return TelloReply("ok") }
            lands.add(1)
            return TelloReply(lands.all.count < 3 ? "error" : "ok")
        }
        let a = await connected()
        a.submit(.land(id: "t1", cause: .operator))
        let first = await result(.land)
        XCTAssertEqual(first, .ok)
        XCTAssertEqual(tello.commands(startingWith: "land").count, 3)
        events.clear()
        a.submit(.land(id: "t1", cause: .landAll))
        let second = await result(.land)
        XCTAssertEqual(second, .ok)
        XCTAssertEqual(tello.commands(startingWith: "land").count, 3)
    }

    func testALandPreemptsTheMovesInFlight() async {
        tello.handler = { $0.hasPrefix("forward") ? TelloReply("ok", delayMs: 200) : TelloReply("ok") }
        let a = await connected()
        a.submit(.lanes(id: "t1", route: route(("forward", 100), ("forward", 100), ("forward", 100))))
        _ = await result(.lanes)
        a.submit(.startLanes(id: "t1"))
        await self.await("first move") { !tello.commands(startingWith: "forward").isEmpty }
        a.submit(.land(id: "t1", cause: .operator))
        let outcome = await result(.land)
        XCTAssertEqual(outcome, .ok)
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(tello.commands(startingWith: "forward").count, 1)
        XCTAssertFalse(events.all.contains { if case .commandResult(_, .startLanes, _) = $0 { return true }; return false })
    }

    func testAnIdleLinkGetsAKeepalive() async {
        _ = await connected()
        await self.await("keepalive") { tello.received.contains("rc 0 0 0 0") }
    }

    func testSilenceReportsLinkDownAndTrafficReportsItUpAgain() async {
        _ = await connected()
        await self.await("link up") { events.all.contains { if case .linkUp = $0 { return true }; return false } }
        tello.streamState = false
        tello.handler = { _ in TelloReply(nil) }
        await self.await("link down") { events.all.contains { if case .linkDown = $0 { return true }; return false } }
        events.clear()
        tello.streamState = true
        await self.await("link up again") { events.all.contains { if case .linkUp = $0 { return true }; return false } }
    }

    func testRawVideoBytesAreAssembledIntoNalUnits() async {
        let a = await connected()
        let nals = Bag<Data>()
        XCTAssertTrue(a.startVideo { nals.add($0) })
        let sc: [UInt8] = [0, 0, 0, 1]
        tello.sendVideo(to: a.localVideoPort, sc + [0x67, 1, 2])
        tello.sendVideo(to: a.localVideoPort, sc + [0x68, 3])
        tello.sendVideo(to: a.localVideoPort, sc + [0x65, 4])
        await self.await("two units") { nals.all.count >= 2 }
        XCTAssertEqual(nals.all[0][4], 0x67)
        XCTAssertEqual(nals.all[1][4], 0x68)
    }

    func testEveryCommandAndReplyIsLoggedByNameOnly() async {
        let a = await connected()
        a.submit(.lanes(id: "t1", route: route(("right", 123))))
        _ = await result(.lanes)
        a.submit(.takeoff(id: "t1", slotCm: 80))
        _ = await result(.takeoff)
        a.submit(.startLanes(id: "t1"))
        _ = await result(.startLanes)
        let tx = pipeline.records.filter { $0.ev == DiagEvent.droneTx }
        let rx = pipeline.records.filter { $0.ev == DiagEvent.droneRx }
        XCTAssertFalse(tx.isEmpty)
        XCTAssertFalse(rx.isEmpty)
        XCTAssertTrue((tx + rx).allSatisfy { $0.lvl == .debug })
        let names = Set(tx.compactMap { record -> String? in
            if case .string(let s)? = record.f["cmd"] { return s }
            return nil
        })
        XCTAssertEqual(names.subtracting(["rc"]), ["command", "takeoff", "right"])
        XCTAssertTrue(rx.allSatisfy { $0.f["msg"] == .string("ok") })
        for record in pipeline.records {
            for case .string(let s) in record.f.values { XCTAssertNil(s.range(of: "\\d{3}", options: .regularExpression), s) }
        }
    }
}
