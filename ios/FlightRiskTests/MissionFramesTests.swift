import DroneLinks
import XCTest
@testable import FlightRisk

private final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var now: Int64 = 1_000_000
    var ms: Int64 { lock.lock(); defer { lock.unlock() }; return now }
    func advance(_ by: Int64) { lock.lock(); now += by; lock.unlock() }
}

@MainActor
final class MissionFramesTests: XCTestCase {
    func testADroneIsLiveWhileItsNewestPictureIsYoungerThanTwoSeconds() {
        let clock = Clock()
        let frames = MissionFrames(clockMs: { clock.ms })
        frames.ingest(id: "drone-1", image: MissionTestImage.make())
        XCTAssertEqual(frames.liveDrones(), ["drone-1"])
        clock.advance(2_000)
        XCTAssertEqual(frames.liveDrones(), ["drone-1"])
        clock.advance(1)
        XCTAssertTrue(frames.liveDrones().isEmpty)
        XCTAssertNotNil(frames.image("drone-1"))
    }

    func testTheNewestPictureAcrossDronesNamesItsDrone() {
        let clock = Clock()
        let frames = MissionFrames(clockMs: { clock.ms })
        XCTAssertNil(frames.newestFrame())
        XCTAssertNil(frames.lastSourceId)
        frames.ingest(id: "drone-1", image: MissionTestImage.make())
        clock.advance(100)
        frames.ingest(id: "drone-2", image: MissionTestImage.make())
        XCTAssertNotNil(frames.newestFrame())
        XCTAssertEqual(frames.lastSourceId, "drone-2")
    }

    func testAStalePictureIsNeverHandedOut() {
        let clock = Clock()
        let frames = MissionFrames(clockMs: { clock.ms })
        frames.ingest(id: "drone-1", image: MissionTestImage.make())
        clock.advance(2_500)
        XCTAssertNil(frames.newestFrame())
    }

    func testTwoPicturesInTheSameMillisecondStayDistinct() {
        let frames = MissionFrames(clockMs: { 5_000 })
        frames.ingest(id: "drone-1", image: MissionTestImage.make())
        let first = frames.newestFrame()?.arrivedAtMs
        frames.ingest(id: "drone-1", image: MissionTestImage.make())
        let second = frames.newestFrame()?.arrivedAtMs
        XCTAssertNotNil(first)
        XCTAssertGreaterThan(second ?? 0, first ?? 0)
    }

    func testTheDirectLinkIsConnectedOnlyWithLiveVideoAndServesTheNewestFrame() {
        let clock = Clock()
        let frames = MissionFrames(clockMs: { clock.ms })
        let link = DirectDroneLink(frames: frames)
        XCTAssertFalse(link.hasConnectedDrone)
        XCTAssertNil(link.newestFrame())
        frames.ingest(id: "drone-1", image: MissionTestImage.make())
        XCTAssertTrue(link.hasConnectedDrone)
        XCTAssertNotNil(link.newestFrame())
        clock.advance(3_000)
        XCTAssertFalse(link.hasConnectedDrone)
    }

    func testTheSearchFrameSourceServesEachDronePictureOnce() {
        let frames = MissionFrames()
        let link = DirectDroneLink(frames: frames)
        let source = DroneFrameSource(link: link)
        frames.ingest(id: "drone-1", image: MissionTestImage.make())
        source.start()
        let served = expectation(description: "served")
        var count = 0
        source.setOnFrameCallback { _ in
            count += 1
            if count == 1 { served.fulfill() }
        }
        wait(for: [served], timeout: 3)
        Thread.sleep(forTimeInterval: 0.6)
        source.stop()
        XCTAssertEqual(count, 1)
    }

    func testClosingForgetsEveryPicture() {
        let frames = MissionFrames()
        frames.ingest(id: "drone-1", image: MissionTestImage.make())
        frames.close()
        XCTAssertNil(frames.image("drone-1"))
        frames.ingest(id: "drone-1", image: MissionTestImage.make())
        XCTAssertTrue(frames.liveDrones().isEmpty)
    }
}
