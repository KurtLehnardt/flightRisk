import CoreGraphics
import Foundation
import SocketIOMini
import XCTest
@testable import FlightRisk

/// The debug-only launch hooks. Tests run in a Debug build, so the hooks exist here; the
/// source-guard tests prove they cannot exist in a Release build, and
/// `e2e/harness/check_release_clean_ios.py` checks a built Release app.
final class E2ELaunchHooksTests: XCTestCase {
    private var suiteNames: [String] = []

    override func tearDown() {
        for name in suiteNames { UserDefaults().removePersistentDomain(forName: name) }
        suiteNames = []
        super.tearDown()
    }

    private func defaults(_ values: [String: Any] = [:]) -> UserDefaults {
        let name = "e2e-hooks-test-\(UUID().uuidString)"
        suiteNames.append(name)
        let suite = UserDefaults(suiteName: name)!
        for (key, value) in values { suite.set(value, forKey: key) }
        return suite
    }

    // MARK: Parsing

    func testNothingSetMeansNoHooks() {
        let hooks = E2ELaunchHooks.parse(defaults())
        XCTAssertEqual(hooks, E2ELaunchHooks())
        XCTAssertNil(hooks.telloHost)
        XCTAssertTrue(hooks.mavlinkHosts.isEmpty)
        XCTAssertFalse(hooks.injectMatch)
    }

    func testMissionHooksParse() {
        let hooks = E2ELaunchHooks.parse(defaults([
            "e2e.telloHost": "127.0.0.1:8889",
            "e2e.mavlinkHosts": "127.0.0.1:14550, [::1]:14560,10.0.2.2:5760",
            "e2e.videoPortBase": "5600",
            "e2e.heading": "90.5",
            "e2e.injectMatch": "YES",
            "e2e.mode": "phone",
        ]))
        XCTAssertEqual(hooks.telloHost, .init(host: "127.0.0.1", port: 8889))
        XCTAssertEqual(hooks.mavlinkHosts, [
            .init(host: "127.0.0.1", port: 14550), .init(host: "::1", port: 14560), .init(host: "10.0.2.2", port: 5760),
        ])
        XCTAssertEqual(hooks.videoPortBase, 5600)
        XCTAssertEqual(hooks.heading, 90.5)
        XCTAssertTrue(hooks.injectMatch)
        XCTAssertEqual(hooks.mode, .phone)
        XCTAssertTrue(hooks.refusedKeys.isEmpty)
    }

    func testTelloHostWithoutPortUsesTheCommandPort() {
        let hooks = E2ELaunchHooks.parse(defaults(["e2e.telloHost": "10.0.2.2"]))
        XCTAssertEqual(hooks.telloHost, .init(host: "10.0.2.2", port: 8889))
    }

    func testModeAcceptsGroundAndIgnoresCase() {
        XCTAssertEqual(E2ELaunchHooks.parse(defaults(["e2e.mode": "Ground"])).mode, .ground)
    }

    func testEveryNonLoopbackHostIsRefused() {
        for host in ["192.168.10.1", "192.168.1.5:8889", "tello.local", "localhost:8889", "8.8.8.8:53", "10.0.2.3:1", "[fe80::1]:14550"] {
            let hooks = E2ELaunchHooks.parse(defaults(["e2e.telloHost": host, "e2e.mavlinkHosts": host]))
            XCTAssertNil(hooks.telloHost, host)
            XCTAssertTrue(hooks.mavlinkHosts.isEmpty, host)
            XCTAssertEqual(hooks.refusedKeys, ["e2e.telloHost", "e2e.mavlinkHosts"], host)
        }
    }

    func testOneBadHostRefusesTheWholeMavlinkList() {
        let hooks = E2ELaunchHooks.parse(defaults(["e2e.mavlinkHosts": "127.0.0.1:14550,192.168.1.9:14550"]))
        XCTAssertTrue(hooks.mavlinkHosts.isEmpty)
        XCTAssertEqual(hooks.refusedKeys, ["e2e.mavlinkHosts"])
    }

    func testBadPortsAreRefused() {
        for text in ["127.0.0.1:0", "127.0.0.1:65536", "127.0.0.1:abc", "127.0.0.1:"] {
            XCTAssertNil(E2ELaunchHooks.endpoint(text, defaultPort: 8889), text)
        }
        XCTAssertNil(E2ELaunchHooks.endpoint("127.0.0.1", defaultPort: nil))
    }

    func testOutOfRangeNumbersAreRefused() {
        for (key, value) in [("e2e.heading", "360"), ("e2e.heading", "-1"), ("e2e.heading", "nan"),
                             ("e2e.videoPortBase", "80"), ("e2e.videoPortBase", "65535"),
                             ("e2e.injectMatch", "maybe"), ("e2e.mode", "drone"), ("e2e.onboardingComplete", "x")] {
            let hooks = E2ELaunchHooks.parse(defaults([key: value]))
            XCTAssertEqual(hooks.refusedKeys, [key], "\(key)=\(value)")
        }
    }

    func testRelativeFixturePathIsRefused() {
        let hooks = E2ELaunchHooks.parse(defaults(["e2e.targetFixture": "../secret.png"]))
        XCTAssertNil(hooks.targetFixture)
        XCTAssertEqual(hooks.refusedKeys, ["e2e.targetFixture"])
    }

    func testDescriptionNeverShowsTheGroundKey() {
        let hooks = E2ELaunchHooks.parse(defaults(["e2e.groundKey": "test-key", "e2e.groundUrl": "ws://127.0.0.1:5555"]))
        XCTAssertFalse(hooks.description.contains("test-key"))
        XCTAssertFalse("\(hooks)".contains("test-key"))
        XCTAssertTrue(hooks.description.contains("e2e.groundKey"))
    }

    // MARK: Applying

    func testOnboardingCompleteWritesBothFlags() {
        let target = defaults()
        E2ELaunchHooks.parse(defaults(["e2e.onboardingComplete": "YES"])).applyOnboarding(to: target)
        XCTAssertTrue(target.bool(forKey: "flightrisk_onboarding_complete"))
        XCTAssertTrue(target.bool(forKey: "flightrisk_privacy_notice_acknowledged"))
    }

    func testOnboardingHookUnsetWritesNothing() {
        let target = defaults()
        E2ELaunchHooks().applyOnboarding(to: target)
        XCTAssertNil(target.object(forKey: "flightrisk_onboarding_complete"))
    }

    private final class MemoryKeyStore: GroundKeyStore, @unchecked Sendable {
        var saved: String?
        func lookupKey() -> GroundKeyLookup { saved.map { .found(GroundAPIKey($0)) } ?? .notFound }
        func saveKey(_ key: String) throws { saved = key }
        func deleteKey() { saved = nil }
    }

    func testGroundHooksUseTheAppsValidationAndKeyStore() {
        let target = defaults()
        let store = MemoryKeyStore()
        let hooks = E2ELaunchHooks.parse(defaults(["e2e.groundUrl": "127.0.0.1:5555", "e2e.groundKey": "test-key"]))
        XCTAssertEqual(hooks.applyGround(defaults: target, keyStore: store), [])
        XCTAssertEqual(GroundConnectionSettings(defaults: target).address, "ws://127.0.0.1:5555")
        XCTAssertEqual(store.saved, "test-key")
    }

    func testGroundHookRefusesAnAddressTheAppRefuses() {
        let target = defaults()
        let hooks = E2ELaunchHooks.parse(defaults(["e2e.groundUrl": "ws://example.com:5555"]))
        XCTAssertEqual(hooks.applyGround(defaults: target, keyStore: MemoryKeyStore()), ["e2e.groundUrl"])
        XCTAssertNil(GroundConnectionSettings(defaults: target).address)
    }

    func testTargetFixtureLoadsTheSyntheticImage() throws {
        let path = repoRoot.appendingPathComponent("e2e/fixtures/mannequin.png").path
        let hooks = E2ELaunchHooks.parse(defaults(["e2e.targetFixture": path]))
        let image = try XCTUnwrap(hooks.loadTargetFixture())
        XCTAssertGreaterThan(image.width, 0)
        XCTAssertGreaterThan(image.height, 0)
    }

    func testMissingOrNonImageFixtureLoadsNothing() {
        XCTAssertNil(E2ELaunchHooks.parse(defaults(["e2e.targetFixture": "/no/such/file.png"])).loadTargetFixture())
        let text = repoRoot.appendingPathComponent("e2e/fixtures/MANIFEST.json").path
        XCTAssertNil(E2ELaunchHooks.parse(defaults(["e2e.targetFixture": text])).loadTargetFixture())
        XCTAssertNil(E2ELaunchHooks().loadTargetFixture())
    }

    // MARK: Debug-only proof

    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private func lines(_ relative: String) throws -> [String] {
        try String(contentsOf: repoRoot.appendingPathComponent(relative), encoding: .utf8)
            .components(separatedBy: "\n")
    }

    /// The hooks file is one `#if DEBUG` block from its first code line to its last, so a
    /// Release build compiles none of it.
    func testHooksFileIsOneDebugBlock() throws {
        let code = try lines("ios/FlightRisk/Config/E2ELaunchHooks.swift")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("//") }
        XCTAssertEqual(code.first, "#if DEBUG")
        XCTAssertEqual(code.last, "#endif")
        XCTAssertEqual(code.filter { $0.hasPrefix("#if") }.count, 1)
        XCTAssertEqual(code.filter { $0 == "#endif" }.count, 1)
    }

    /// Any app source that names a hook does so only inside a plain `#if DEBUG` region.
    func testEveryUseOfAHookInTheAppIsInsideDebug() throws {
        let appDir = repoRoot.appendingPathComponent("ios/FlightRisk")
        let walker = try XCTUnwrap(FileManager.default.enumerator(at: appDir, includingPropertiesForKeys: nil))
        var checked = 0
        for case let url as URL in walker where url.pathExtension == "swift" {
            if url.lastPathComponent == "E2ELaunchHooks.swift" { continue }
            let relative = String(url.path.dropFirst(repoRoot.path.count + 1))
            var stack: [Bool] = []   // true for a plain `#if DEBUG` region
            for (number, line) in try lines(relative).enumerated() {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("#if ") { stack.append(trimmed == "#if DEBUG") }
                else if trimmed.hasPrefix("#else") || trimmed.hasPrefix("#elseif") { if !stack.isEmpty { stack[stack.count - 1] = false } }
                else if trimmed.hasPrefix("#endif") { _ = stack.popLast() }
                else if !trimmed.hasPrefix("//"), trimmed.contains("E2ELaunchHooks") || trimmed.contains("\"e2e.") {
                    checked += 1
                    XCTAssertTrue(stack.contains(true), "\(relative):\(number + 1) uses a debug hook outside #if DEBUG")
                }
            }
        }
        XCTAssertGreaterThan(checked, 0, "FlightRiskApp.swift must use the hooks")
    }

    /// project.yml must not turn the DEBUG flag on for Release or name a hook.
    func testProjectSettingsDoNotEnableDebugInRelease() throws {
        let yml = try lines("ios/project.yml").joined(separator: "\n")
        XCTAssertFalse(yml.contains("DEBUG"), "project.yml must not set a DEBUG compilation condition")
        XCTAssertFalse(yml.contains("e2e."))
    }
}
