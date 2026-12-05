import Network
import XCTest
@testable import DroneLinks

final class DroneNetworkTests: XCTestCase {
    func testUdpParametersRequireWifiAndProhibitCellular() {
        let p = DroneNetwork.udpParameters()
        XCTAssertEqual(p.requiredInterfaceType, .wifi)
        XCTAssertTrue((p.prohibitedInterfaceTypes ?? []).contains(.cellular))
        XCTAssertTrue(p.prohibitExpensivePaths)
    }

    func testTcpParametersFollowTheSameRules() {
        let p = DroneNetwork.tcpParameters()
        XCTAssertEqual(p.requiredInterfaceType, .wifi)
        XCTAssertTrue((p.prohibitedInterfaceTypes ?? []).contains(.cellular))
    }

    func testApplyOverridesExistingParameters() {
        let base = NWParameters.udp
        base.requiredInterfaceType = .cellular
        let p = DroneNetwork.apply(to: base)
        XCTAssertEqual(p.requiredInterfaceType, .wifi)
    }

    private final class SnapshotBox: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [PathSnapshot] = []
        func append(_ s: PathSnapshot) { lock.lock(); items.append(s); lock.unlock() }
        var values: [PathSnapshot] { lock.lock(); defer { lock.unlock() }; return items }
    }

    private final class FakeWatch: PathWatch {
        var current = PathSnapshot(wifiAvailable: false, cellularAvailable: false, defaultPathHasInternet: false)
        var handler: (@Sendable (PathSnapshot) -> Void)?
        func start(_ handler: @escaping @Sendable (PathSnapshot) -> Void) { self.handler = handler }
        func stop() { handler = nil }
    }

    func testPathWatchProtocolDeliversSnapshots() {
        let watch = FakeWatch()
        let seen = SnapshotBox()
        watch.start { seen.append($0) }
        let s = PathSnapshot(wifiAvailable: true, cellularAvailable: true, defaultPathHasInternet: false)
        watch.current = s
        watch.handler?(s)
        watch.stop()
        XCTAssertEqual(seen.values, [s])
        XCTAssertNil(watch.handler)
    }

    func testSystemPathWatchStartsAndStops() {
        let watch = SystemPathWatch()
        watch.start { _ in }
        watch.stop()
    }
}
