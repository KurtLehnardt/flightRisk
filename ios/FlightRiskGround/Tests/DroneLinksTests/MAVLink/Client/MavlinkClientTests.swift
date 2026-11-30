import Foundation
import Network
import XCTest
import MissionCore
@testable import DroneLinks

/// The client end to end over real loopback sockets against `LoopbackVehicle`. Every transport here uses plain
/// parameters on 127.0.0.1; the production parameters are checked separately and never opened.
final class MavlinkClientTests: XCTestCase {
    private var closers: [() -> Void] = []

    override func tearDown() {
        Diag.uninstall()
        for c in closers.reversed() { c() }
        closers = []
        super.tearDown()
    }

    private let items: [MavMissionItem] = [
        .takeoff(latE7: 406_894_000, lonE7: -1_117_310_000, altCm: 1000),
        .speed(cmPerS: 300),
        .waypoint(latE7: 406_894_450, lonE7: -1_117_310_000, altCm: 1000),
        .waypoint(latE7: 406_894_450, lonE7: -1_117_306_000, altCm: 1000),
        .return,
    ]
    private let home = HomePoint(latE7: 406_894_000, lonE7: -1_117_310_000)

    private func vehicle(_ autopilot: Autopilot) -> LoopbackVehicle {
        let v = LoopbackVehicle(autopilot)
        if autopilot == .ardupilot {
            v.params["FS_GCS_ENABLE"] = (1.0, 2)
            v.params["FS_GCS_TIMEOUT"] = (5.0, 9)
        } else {
            v.params["NAV_DLL_ACT"] = (2.0, 6)
            v.params["COM_DL_LOSS_T"] = (10.0, 6)
        }
        return v
    }

    private func udpServer(_ v: LoopbackVehicle) -> UdpLoopbackServer {
        let s = UdpLoopbackServer(v)
        closers.append { s.close() }
        return s
    }

    private func udpClient(port: Int, droneId: String = "d1") throws -> MavlinkClient {
        let transport = try XCTUnwrap(UdpMavTransport.host(MissionFixturesDroneLinks.requireLoopback("127.0.0.1"), port: port, parameters: .udp))
        let client = MavlinkClient(droneId: droneId, transport: transport)
        closers.append { client.close() }
        return client
    }

    private func ok<T>(_ outcome: MavOutcome<T>, file: StaticString = #filePath, line: UInt = #line) throws -> T {
        guard case let .ok(v) = outcome else {
            XCTFail("expected ok but was \(outcome)", file: file, line: line)
            throw XCTSkip("not ok")
        }
        return v
    }

    private func settle(_ ms: UInt64 = 250) async {
        try? await Task.sleep(nanoseconds: ms * 1_000_000)
    }

    private func fullFlow(_ client: MavlinkClient, _ v: LoopbackVehicle, push: () -> Void) async throws {
        let info = try ok(await client.connect(timeoutMs: 5000))
        XCTAssertEqual(info.autopilot, v.autopilot)
        let streams = try ok(await client.requestStreams())
        XCTAssertEqual(Set(streams.accepted), [33, 1, 147, 24, 245, 42])
        let homeReading = try ok(await client.requestHome())
        XCTAssertEqual(homeReading, HomePosition(latE7: 406_894_000, lonE7: -1_117_310_000, altMm: 1_600_000))
        let version = try ok(await client.readVersion())
        XCTAssertEqual(version.version, v.autopilot == .ardupilot ? "4.6.3" : "1.17.0")
        let param = v.autopilot == .ardupilot ? "FS_GCS_ENABLE" : "NAV_DLL_ACT"
        let reading = try ok(await client.readParam(param))
        XCTAssertEqual(reading.value, v.autopilot == .ardupilot ? 1.0 : 2.0)
        _ = try ok(await client.uploadMission(items, home: home))
        XCTAssertEqual(v.read { v.receivedItems.count }, v.autopilot == .ardupilot ? 6 : 5)
        _ = try ok(await client.start())
        XCTAssertTrue(v.read { v.armed })
        // Hold mode first, then arm, then MISSION_START.
        let interval = MavIds.cmdSetMessageInterval
        XCTAssertEqual(
            Array(v.read { v.receivedCommands }.prefix(11)),
            [interval, interval, interval, interval, interval, interval, MavIds.cmdRequestMessage, MavIds.cmdRequestMessage,
             MavIds.cmdDoSetMode, MavIds.cmdComponentArmDisarm, MavIds.cmdMissionStart])
        push()
        await settle()
        var snap = client.snapshot()
        XCTAssertTrue(snap.linkUp)
        XCTAssertEqual(snap.role, .mission)
        XCTAssertEqual(snap.commanded, true)
        XCTAssertEqual(snap.armed, true)
        XCTAssertEqual(snap.latE7, 406_894_000)
        XCTAssertEqual(snap.batteryPct, 80)
        _ = try ok(await client.hold())
        push()
        await settle()
        snap = client.snapshot()
        XCTAssertEqual(snap.role, .hold)
        XCTAssertEqual(snap.commanded, true)
        _ = try ok(await client.resume())
        _ = try ok(await client.returnHome())
        push()
        await settle()
        XCTAssertEqual(client.snapshot().role, .return)
        _ = try ok(await client.land())
        push()
        await settle()
        snap = client.snapshot()
        XCTAssertEqual(snap.role, .land)
        XCTAssertEqual(snap.commanded, true)
    }

    func testFlowOverUdpAgainstArduCopter() async throws {
        let v = vehicle(.ardupilot)
        let server = udpServer(v)
        let client = try udpClient(port: server.port)
        try await fullFlow(client, v) { server.pushTelemetry() }
    }

    func testFlowOverUdpAgainstPx4() async throws {
        let v = vehicle(.px4)
        let server = udpServer(v)
        let client = try udpClient(port: server.port)
        try await fullFlow(client, v) { server.pushTelemetry() }
    }

    func testFlowOverTcp() async throws {
        let v = vehicle(.ardupilot)
        let server = TcpLoopbackServer(v)
        closers.append { server.close() }
        let client = MavlinkClient(droneId: "d1", transport: TcpMavTransport(host: "127.0.0.1", port: server.port))
        closers.append { client.close() }
        try await fullFlow(client, v) { server.pushTelemetry() }
    }

    func testListenModeStaysSilentUntilTheVehicleSpeaksThenAnswersItsSource() async throws {
        let v = vehicle(.px4)
        let server = udpServer(v)
        let transport = try XCTUnwrap(UdpMavTransport.listen(port: 0, parameters: .udp))
        XCTAssertTrue(transport.isListening)
        XCTAssertGreaterThan(transport.localPort, 0)
        let client = MavlinkClient(droneId: "d1", transport: transport)
        closers.append { client.close() }
        async let connecting = client.connect(timeoutMs: 5000)
        await settle(1500)
        XCTAssertEqual(v.read { v.heartbeatsReceived }, 0, "the phone sends nothing before the vehicle speaks")
        server.speakTo(clientPort: transport.localPort)
        let info = try ok(await connecting)
        XCTAssertEqual(info.autopilot, .px4)
        await settle(300)
        XCTAssertGreaterThanOrEqual(v.read { v.heartbeatsReceived }, 1, "the phone answers with its heartbeat")
    }

    func testHostModeSendsItsHeartbeatFirstAndStopsOnClose() async throws {
        let v = vehicle(.ardupilot)
        let server = udpServer(v)
        let client = try udpClient(port: server.port)
        _ = try ok(await client.connect(timeoutMs: 5000))
        XCTAssertGreaterThanOrEqual(v.read { v.heartbeatsReceived }, 1)
        client.close()
        await settle(300)
        let after = v.read { v.heartbeatsReceived }
        await settle(1500)
        XCTAssertEqual(v.read { v.heartbeatsReceived }, after, "no heartbeat after close")
    }

    func testConnectTimesOutWhenNobodyAnswers() async throws {
        let v = vehicle(.ardupilot)
        let server = UdpLoopbackServer(v)
        let port = server.port
        server.close()
        let client = try udpClient(port: port)
        let result = await client.connect(timeoutMs: 500)
        XCTAssertTrue(result.isTimeout, "\(result)")
    }

    func testOperationsBeforeConnectAreRefused() async throws {
        let v = vehicle(.ardupilot)
        let server = udpServer(v)
        let client = try udpClient(port: server.port)
        let results = [await client.land(), await client.returnHome(), await client.start(), await client.hold(), await client.resume()]
        for r in results { XCTAssertEqual(r.refusedReason, "not_connected") }
        XCTAssertEqual(v.read { v.receivedCommands.count }, 0)
    }

    func testARefusedArmStopsTheStartBeforeMissionStart() async throws {
        let v = vehicle(.ardupilot)
        v.refuse[MavIds.cmdComponentArmDisarm] = 4
        let server = udpServer(v)
        let client = try udpClient(port: server.port)
        _ = try ok(await client.connect(timeoutMs: 5000))
        let result = await client.start()
        XCTAssertEqual(result.refusedReason, "denied")
        XCTAssertEqual(result.refusedDetails, ["step": "arm", "mav_result": 4])
        XCTAssertFalse(v.read { v.receivedCommands }.contains(MavIds.cmdMissionStart))
    }

    func testParameterAliasesAndArduCopter47ParamError() async throws {
        let v = vehicle(.ardupilot)
        v.paramErrors = true
        v.params["MAV_GCS_SYSID"] = (255.0, 4)
        let server = udpServer(v)
        let client = try udpClient(port: server.port)
        _ = try ok(await client.connect(timeoutMs: 5000))
        let alias = try ok(await client.readParam("SYSID_MYGCS", "MAV_GCS_SYSID"))
        XCTAssertEqual(alias, ParamReading(name: "MAV_GCS_SYSID", value: 255.0, type: 4))
        let missing = await client.readParam("NOPE")
        XCTAssertEqual(missing.refusedReason, "param_error")
        XCTAssertEqual(missing.refusedDetails, ["param_error": 1])
    }

    func testMissionRefusedByTheVehicle() async throws {
        let v = vehicle(.px4)
        v.missionAckResult = 4
        let server = udpServer(v)
        let client = try udpClient(port: server.port)
        _ = try ok(await client.connect(timeoutMs: 5000))
        let result = await client.uploadMission(items, home: home)
        XCTAssertEqual(result.refusedReason, "mission_refused")
        XCTAssertEqual(result.refusedDetails, ["mission_result": 4])
    }

    func testUploadedItemsCarryTheFramesAndTheNaNYaw() async throws {
        let v = vehicle(.ardupilot)
        let server = udpServer(v)
        let client = try udpClient(port: server.port)
        _ = try ok(await client.connect(timeoutMs: 5000))
        _ = try ok(await client.uploadMission(items, home: home))
        // seq, frame, command, x, y, z, param4
        let all = v.read { v.receivedItems }
        func byCommand(_ c: Double) -> [[Double]] { all.filter { $0[2] == c } }
        XCTAssertEqual(byCommand(16).first?[1], 0)
        XCTAssertEqual(byCommand(22).map { $0[1] }, [3])
        XCTAssertEqual(byCommand(178).map { $0[1] }, [2])
        XCTAssertEqual(byCommand(20).map { $0[1] }, [2])
        XCTAssertEqual(byCommand(16).dropFirst().map { $0[1] }, [3, 3])
        XCTAssertTrue(byCommand(22)[0][6].isNaN)
        XCTAssertTrue(byCommand(16)[1][6].isNaN)
    }

    func testProductionTransportParametersKeepTheLinkOnWifi() {
        // Never opened: this only checks which parameters a default transport would use.
        let p = UdpMavTransport.defaultParameters()
        XCTAssertEqual(p.requiredInterfaceType, .wifi)
        XCTAssertEqual(p.prohibitedInterfaceTypes?.contains(.cellular), true)
        XCTAssertTrue(p.prohibitExpensivePaths)
    }

    func testTcpAddressesAreNotUdpTransports() {
        XCTAssertNil(UdpMavTransport.open(.tcpOut("127.0.0.1", 5760), parameters: .udp))
    }

    func testTheTestTransportRefusesANonLoopbackHost() {
        XCTAssertFalse(MissionFixturesDroneLinks.isAllowed(host: "192.168.10.1"))
        XCTAssertFalse(MissionFixturesDroneLinks.isAllowed(host: "192.168.4.1"))
    }

    func testTheDiagnosticsLogEveryCommandAndReplyByNameWithoutCoordinates() async throws {
        let pipeline = InMemoryDiagPipeline()
        Diag.install(pipeline: pipeline, config: DiagConfig(app: "test"), threshold: .debug)
        let v = vehicle(.ardupilot)
        let server = udpServer(v)
        let client = try udpClient(port: server.port)
        _ = try ok(await client.connect(timeoutMs: 5000))
        _ = try ok(await client.requestHome())
        _ = try ok(await client.uploadMission(items, home: home))
        _ = try ok(await client.readParam("FS_GCS_ENABLE"))
        _ = try ok(await client.start())
        _ = try ok(await client.land())
        let records = pipeline.records
        let tx = records.filter { $0.ev == DiagEvent.droneTx }
        let rx = records.filter { $0.ev == DiagEvent.droneRx }
        XCTAssertFalse(tx.isEmpty)
        XCTAssertFalse(rx.isEmpty)
        XCTAssertTrue(records.allSatisfy { $0.lvl == .debug })
        func text(_ r: DiagRecord, _ key: String) -> String? {
            if case let .string(s)? = r.f[key] { return s }
            return nil
        }
        let txNames = tx.compactMap { text($0, "cmd") }
        for name in ["COMMAND_LONG:DO_SET_MODE", "COMMAND_LONG:COMPONENT_ARM_DISARM", "COMMAND_LONG:MISSION_START", "COMMAND_LONG:NAV_LAND",
                     "COMMAND_LONG:REQUEST_MESSAGE", "PARAM_REQUEST_READ", "MISSION_COUNT", "MISSION_ITEM_INT"] {
            XCTAssertTrue(txNames.contains(name), "\(name) logged: \(txNames)")
        }
        let rxNames = rx.compactMap { text($0, "msg") }
        for name in ["COMMAND_ACK:NAV_LAND", "COMMAND_ACK:MISSION_START", "PARAM_VALUE", "MISSION_REQUEST", "MISSION_ACK", "HOME_POSITION"] {
            XCTAssertTrue(rxNames.contains(name), "\(name) logged: \(rxNames)")
        }
        XCTAssertTrue(rx.filter { (text($0, "msg") ?? "").hasPrefix("COMMAND_ACK") }.allSatisfy { text($0, "result") == "accepted" })
        let allowed: Set<String> = ["drone", "proto", "seq", "cmd", "msg", "latency_ms", "result"]
        for r in tx + rx {
            XCTAssertEqual(text(r, "drone"), "d1")
            XCTAssertEqual(text(r, "proto"), "mavlink")
            XCTAssertNotNil(r.f["seq"])
            XCTAssertTrue(Set(r.f.keys).isSubset(of: allowed), "\(r.f.keys)")
        }
        // No coordinates in any record, in any field.
        let everything = records.map { $0.json() }.joined(separator: "\n")
        for needle in ["406894", "1117310", "1117306", "40.68", "-111.7"] {
            XCTAssertFalse(everything.contains(needle), "record leaks \(needle)")
        }
    }
}
