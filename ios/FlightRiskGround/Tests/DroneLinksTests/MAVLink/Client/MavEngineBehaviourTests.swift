import XCTest
@testable import DroneLinks

/// Behaviour the transcripts do not script: command ranks, link events, address parsing and the fixture tables.
final class MavEngineBehaviourTests: XCTestCase {
    func testLandCancelsAStartThatIsWaitingForItsArm() {
        let rig = MavRig()
        rig.connect(customMode: 0)
        let start = rig.engine.start(now: rig.t)
        XCTAssertEqual(rig.commands, [MavIds.cmdDoSetMode])
        rig.ack(MavIds.cmdDoSetMode)
        XCTAssertEqual(rig.commands, [MavIds.cmdDoSetMode, MavIds.cmdComponentArmDisarm])
        let land = rig.engine.land(now: rig.t)
        XCTAssertEqual(start.result?.refusedReason, "superseded")
        XCTAssertEqual(start.result?.refusedDetails, ["step": "arm"])
        XCTAssertEqual(rig.commands.last, MavIds.cmdNavLand)
        // The arm ACK that comes late must not start the mission.
        rig.ack(MavIds.cmdComponentArmDisarm)
        rig.ack(MavIds.cmdNavLand)
        XCTAssertTrue(land.result?.isOk == true)
        XCTAssertFalse(rig.commands.contains(MavIds.cmdMissionStart))
        rig.at(10_000)
        XCTAssertFalse(rig.commands.contains(MavIds.cmdMissionStart))
    }

    func testHoldCancelsALaterStepOfTheStartSequence() {
        let rig = MavRig(.px4)
        rig.connect(customMode: 196_608)
        let start = rig.engine.start(now: rig.t)
        rig.ack(MavIds.cmdDoSetMode)
        let hold = rig.engine.hold(now: rig.t)
        XCTAssertEqual(start.result?.refusedReason, "superseded")
        XCTAssertEqual(start.result?.refusedDetails, ["step": "arm"])
        rig.ack(MavIds.cmdComponentArmDisarm)
        rig.ack(MavIds.cmdDoSetMode)
        XCTAssertTrue(hold.result?.isOk == true)
        XCTAssertFalse(rig.commands.contains(MavIds.cmdMissionStart))
    }

    func testALowerRankedCommandIsRefusedWhileAHigherOneIsPending() {
        let rig = MavRig()
        rig.connect()
        let land = rig.engine.land(now: rig.t)
        let ret = rig.engine.returnHome(now: rig.t)
        let hold = rig.engine.hold(now: rig.t)
        let resume = rig.engine.resume(now: rig.t)
        for op in [ret, hold, resume] {
            XCTAssertEqual(op.result?.refusedReason, "superseded")
            XCTAssertEqual(op.result?.refusedDetails, [:])
        }
        XCTAssertEqual(rig.commands, [MavIds.cmdNavLand])
        rig.ack(MavIds.cmdNavLand)
        XCTAssertTrue(land.result?.isOk == true)
        // Once the land has ended, commands are accepted again.
        let later = rig.engine.hold(now: rig.t)
        XCTAssertFalse(later.isDone)
    }

    func testReturnCancelsAQueuedResume() {
        let rig = MavRig()
        rig.connect()
        let resume = rig.engine.resume(now: rig.t)
        let ret = rig.engine.returnHome(now: rig.t)
        XCTAssertEqual(resume.result?.refusedReason, "superseded")
        rig.ack(MavIds.cmdNavReturnToLaunch)
        XCTAssertTrue(ret.result?.isOk == true)
        XCTAssertEqual(rig.commands, [MavIds.cmdDoSetMode, MavIds.cmdNavReturnToLaunch])
    }

    func testTheLinkListenerReportsLossAndRecovery() {
        let rig = MavRig()
        rig.connect()
        XCTAssertEqual(rig.links, [true])
        rig.at(2_999)
        XCTAssertEqual(rig.links, [true])
        rig.at(3_000)
        XCTAssertEqual(rig.links, [true, false])
        rig.vehicle("HEARTBEAT", ["type": 2, "autopilot": 3, "base_mode": 81, "custom_mode": 3, "system_status": 3, "mavlink_version": 3])
        XCTAssertEqual(rig.links, [true, false, true])
        XCTAssertTrue(rig.engine.snapshot(now: rig.t).controlLink)
    }

    func testAVehicleThatStaysSilentNeverComesUp() {
        let rig = MavRig()
        rig.engine.connect(now: 0)
        rig.at(20_000)
        let snap = rig.engine.snapshot(now: 20_000)
        XCTAssertFalse(snap.linkUp)
        XCTAssertFalse(snap.controlLink)
        XCTAssertNil(snap.mode)
    }

    func testAZeroZeroPositionIsNoPosition() {
        let rig = MavRig()
        rig.connect()
        rig.vehicle("GLOBAL_POSITION_INT", ["lat": 0, "lon": 0, "relative_alt": 0, "hdg": 1])
        XCTAssertNil(rig.engine.snapshot(now: rig.t).latE7)
        rig.vehicle("GLOBAL_POSITION_INT", ["lat": 406_894_450, "lon": -1_117_306_000, "relative_alt": 5000, "hdg": 1])
        XCTAssertEqual(rig.engine.snapshot(now: rig.t).latE7, 406_894_450)
    }

    func testStoppedHeartbeatsStaySilent() {
        let rig = MavRig()
        rig.connect()
        rig.engine.stopHeartbeats()
        rig.at(5_000)
        XCTAssertTrue(rig.sent.allSatisfy { $0.message.name != "HEARTBEAT" })
    }

    func testAMissionNeedsTheHomePointOnArduPilotOnly() {
        let ap = MavRig(.ardupilot)
        ap.connect()
        XCTAssertEqual(ap.engine.uploadMission([.return], home: nil, now: ap.t).result?.refusedReason, "home_required")
        let px4 = MavRig(.px4)
        px4.connect()
        XCTAssertFalse(px4.engine.uploadMission([.return], home: nil, now: px4.t).isDone)
    }

    func testParameterNamesAreLimitedToSixteenCharacters() {
        let rig = MavRig()
        rig.connect()
        let op = rig.engine.readParam(["A_NAME_THAT_IS_FAR_TOO_LONG"], now: rig.t)
        XCTAssertEqual(op.result?.refusedReason, "bad_param_name")
        XCTAssertTrue(rig.sent.isEmpty)
    }

    func testAddressesParse() {
        XCTAssertEqual(MavAddress.parse("192.168.4.1:14550"), .host("192.168.4.1", 14550))
        XCTAssertEqual(MavAddress.parse("listen"), .listen(14550))
        XCTAssertEqual(MavAddress.parse("listen:14540"), .listen(14540))
        XCTAssertEqual(MavAddress.parse("udpin://0.0.0.0:14540"), .listen(14540))
        XCTAssertEqual(MavAddress.parse("udpout://127.0.0.1:14550"), .host("127.0.0.1", 14550))
        XCTAssertEqual(MavAddress.parse("tcpout://127.0.0.1:5760"), .tcpOut("127.0.0.1", 5760))
        for bad in ["", "nonsense", "host:", "host:0", "host:70000", ":14550", "listen:x"] {
            XCTAssertNil(MavAddress.parse(bad), bad)
        }
    }

    func testTheModeTablesMatchTheFixture() {
        let t = MavFx.transcripts
        let modes = t["modes"] as! [String: [[String: Any]]]
        let setMode = t["set_mode"] as! [String: [String: [NSNumber]]]
        for (key, autopilot) in [("ardupilot", Autopilot.ardupilot), ("px4", Autopilot.px4)] {
            let rows = modes[key]!
            XCTAssertEqual(rows.count, MavModes.table(autopilot).count, key)
            for r in rows {
                let info = MavModes.lookup(autopilot, (r["custom_mode"] as! NSNumber).int64Value)
                XCTAssertEqual(info.name, r["name"] as? String)
                XCTAssertEqual(info.role.wire, r["role"] as? String)
            }
            XCTAssertEqual(MavModes.lookup(autopilot, 12345), ModeInfo("MODE_12345", .other))
            for (role, params) in setMode[key]! {
                let want = params.map(\.floatValue)
                let got = MavModes.setModeParams(autopilot, ModeRole(rawValue: role)!)!
                XCTAssertEqual(want, [got.p1, got.p2, got.p3], "\(key) \(role)")
            }
        }
        let types = (t["multirotor_types"] as! [[String: Any]]).map { $0["type"] as! Int }
        XCTAssertEqual(Set(types), multirotorTypes)
        let streams = (t["streams"] as! [[String: Any]]).map { ($0["msgid"] as! Int, $0["interval_us"] as! Int) }
        XCTAssertEqual(streams.map(\.0), MavIds.streams.map(\.msgid))
        XCTAssertEqual(streams.map(\.1), MavIds.streams.map(\.intervalUs))
        let timing = t["timing"] as! [String: Any]
        let config = MavConfig()
        XCTAssertEqual(timing["tries"] as? Int, config.tries)
        XCTAssertEqual(timing["retry_ms"] as? Int64, config.retryMs)
        XCTAssertEqual(timing["heartbeat_ms"] as? Int64, config.heartbeatMs)
        XCTAssertEqual(timing["link_loss_ms"] as? Int64, config.linkLossMs)
        XCTAssertEqual(timing["mission_idle_ms"] as? Int64, config.missionIdleMs)
    }

    func testEveryBehaviourOfTheFixtureHasATranscriptForBothAutopilots() {
        let list = MavFx.transcripts["transcripts"] as! [[String: Any]]
        XCTAssertEqual(list.count, 72)
        let byBehaviour = Dictionary(grouping: list, by: { $0["behaviour"] as! String })
        XCTAssertEqual(byBehaviour.count, 31)
        for (b, cases) in byBehaviour {
            let aps = Set(cases.map { $0["autopilot"] as! String })
            XCTAssertTrue(aps.contains("ardupilot") && aps.contains("px4"), "\(b) has ardupilot and px4: \(aps)")
        }
    }

    func testParametersDecodeByteWiseOnPx4AndByCastOnArduPilot() {
        let bits = Float(bitPattern: 0xFFFF_FFFE)
        XCTAssertEqual(MavlinkEngine.decodeParam(.px4, 6, bits), -2)
        XCTAssertEqual(MavlinkEngine.decodeParam(.px4, 2, Float(bitPattern: 0xFE)), -2)
        XCTAssertEqual(MavlinkEngine.decodeParam(.px4, 1, Float(bitPattern: 0x1FE)), 254)
        XCTAssertEqual(MavlinkEngine.decodeParam(.px4, 9, 1.5), 1.5)
        XCTAssertEqual(MavlinkEngine.decodeParam(.ardupilot, 2, 2.0), 2.0)
    }
}
