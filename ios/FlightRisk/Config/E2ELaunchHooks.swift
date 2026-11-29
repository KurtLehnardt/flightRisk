// Debug-only launch hooks for the end-to-end tests (Maestro `launchApp` arguments).
//
// The whole file is inside `#if DEBUG`, so a Release build contains none of these types, keys
// or strings. `e2e/harness/check_release_clean_ios.py` proves that on a Release build, and
// `E2ELaunchHooksTests` proves the file and every use of it stay inside `#if DEBUG`.
#if DEBUG
import CoreGraphics
import Foundation
import ImageIO

/// The values of the `e2e.*` launch arguments. A launch argument `-e2e.telloHost 127.0.0.1`
/// reaches the process as a UserDefaults argument-domain value, so the parser reads a
/// `UserDefaults` and a test passes its own suite.
struct E2ELaunchHooks: Equatable, CustomStringConvertible {
    /// A `host:port` the hooks accept. Only loopback and the emulator host alias are allowed.
    struct Endpoint: Equatable {
        let host: String
        let port: Int
    }

    enum Mode: String, Equatable {
        case phone
        case ground
    }

    static let telloHostKey = "e2e.telloHost"
    static let mavlinkHostsKey = "e2e.mavlinkHosts"
    static let videoPortBaseKey = "e2e.videoPortBase"
    static let headingKey = "e2e.heading"
    static let injectMatchKey = "e2e.injectMatch"
    static let modeKey = "e2e.mode"
    static let groundUrlKey = "e2e.groundUrl"
    static let groundKeyKey = "e2e.groundKey"
    static let targetFixtureKey = "e2e.targetFixture"
    static let onboardingCompleteKey = "e2e.onboardingComplete"

    /// Every key the hooks read.
    static let allKeys = [
        telloHostKey, mavlinkHostsKey, videoPortBaseKey, headingKey, injectMatchKey, modeKey,
        groundUrlKey, groundKeyKey, targetFixtureKey, onboardingCompleteKey,
    ]

    /// The only hosts a hook may name. Tests never reach a real drone or a real network.
    static let allowedHosts: Set<String> = ["127.0.0.1", "::1", "10.0.2.2"]

    /// The default Tello command port, used when `e2e.telloHost` has no port.
    static let telloCommandPort = 8889

    /// The Tello host (and command port) of the mission, from `e2e.telloHost`.
    var telloHost: Endpoint?
    /// The MAVLink vehicles, one per drone, from `e2e.mavlinkHosts` (comma-separated `host:port`).
    var mavlinkHosts: [Endpoint] = []
    /// The first local RTP video port; drone n listens on base + n.
    var videoPortBase: Int?
    /// A fixed compass heading in degrees, 0 up to but not including 360.
    var heading: Double?
    /// True when the debug "inject a match alert" control is wanted. No image is involved.
    /// The mission UI (task I3) reads it from `E2ELaunchHooks.current`.
    var injectMatch = false
    var mode: Mode?
    /// The ground address; the app validates it with its own rules when it applies it.
    var groundUrl: String?
    /// The ground key. It is never printed: see `description`.
    var groundKey: String?
    /// An absolute path to a synthetic fixture image.
    var targetFixture: String?
    var onboardingComplete: Bool?
    /// Keys whose value was refused, for the test log. Holds key names only, never values.
    var refusedKeys: [String] = []

    var description: String {
        "E2ELaunchHooks(keys: \(Self.allKeys.filter { isSet($0) }), refused: \(refusedKeys))"
    }

    private func isSet(_ key: String) -> Bool {
        switch key {
        case Self.telloHostKey: return telloHost != nil
        case Self.mavlinkHostsKey: return !mavlinkHosts.isEmpty
        case Self.videoPortBaseKey: return videoPortBase != nil
        case Self.headingKey: return heading != nil
        case Self.injectMatchKey: return injectMatch
        case Self.modeKey: return mode != nil
        case Self.groundUrlKey: return groundUrl != nil
        case Self.groundKeyKey: return groundKey != nil
        case Self.targetFixtureKey: return targetFixture != nil
        case Self.onboardingCompleteKey: return onboardingComplete != nil
        default: return false
        }
    }

    /// The hooks of this launch.
    static let current = E2ELaunchHooks.parse(UserDefaults.standard)

    static func parse(_ defaults: UserDefaults) -> E2ELaunchHooks {
        var hooks = E2ELaunchHooks()
        func text(_ key: String) -> String? {
            guard let raw = defaults.string(forKey: key) else { return nil }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }

        if let value = text(telloHostKey) {
            if let endpoint = endpoint(value, defaultPort: telloCommandPort) { hooks.telloHost = endpoint }
            else { hooks.refusedKeys.append(telloHostKey) }
        }
        if let value = text(mavlinkHostsKey) {
            let parts = value.split(separator: ",", omittingEmptySubsequences: false).map { String($0) }
            let parsed = parts.map { endpoint($0, defaultPort: nil) }
            if parsed.isEmpty || parsed.contains(where: { $0 == nil }) { hooks.refusedKeys.append(mavlinkHostsKey) }
            else { hooks.mavlinkHosts = parsed.compactMap { $0 } }
        }
        if let value = text(videoPortBaseKey) {
            // Room for four drones above the base.
            if let port = Int(value), (1024...65_531).contains(port) { hooks.videoPortBase = port }
            else { hooks.refusedKeys.append(videoPortBaseKey) }
        }
        if let value = text(headingKey) {
            if let degrees = Double(value), degrees.isFinite, degrees >= 0, degrees < 360 { hooks.heading = degrees }
            else { hooks.refusedKeys.append(headingKey) }
        }
        if let value = text(injectMatchKey) {
            if let flag = bool(value) { hooks.injectMatch = flag } else { hooks.refusedKeys.append(injectMatchKey) }
        }
        if let value = text(modeKey) {
            if let mode = Mode(rawValue: value.lowercased()) { hooks.mode = mode } else { hooks.refusedKeys.append(modeKey) }
        }
        hooks.groundUrl = text(groundUrlKey)
        hooks.groundKey = text(groundKeyKey)
        if let value = text(targetFixtureKey) {
            if value.hasPrefix("/") { hooks.targetFixture = value } else { hooks.refusedKeys.append(targetFixtureKey) }
        }
        if let value = text(onboardingCompleteKey) {
            if let flag = bool(value) { hooks.onboardingComplete = flag } else { hooks.refusedKeys.append(onboardingCompleteKey) }
        }
        return hooks
    }

    private static func bool(_ text: String) -> Bool? {
        switch text.lowercased() {
        case "yes", "true", "1": return true
        case "no", "false", "0": return false
        default: return nil
        }
    }

    /// Parses `host:port` or `[v6]:port`; a bare host takes `defaultPort` when one is given.
    /// Returns nil for any host outside `allowedHosts` and for a port outside 1 to 65535.
    static func endpoint(_ text: String, defaultPort: Int?) -> Endpoint? {
        let value = text.trimmingCharacters(in: .whitespaces)
        var host = value
        var portText: String?
        if value.hasPrefix("[") {
            guard let close = value.firstIndex(of: "]") else { return nil }
            host = String(value[value.index(after: value.startIndex)..<close])
            let rest = value[value.index(after: close)...]
            if !rest.isEmpty {
                guard rest.hasPrefix(":") else { return nil }
                portText = String(rest.dropFirst())
            }
        } else if value.filter({ $0 == ":" }).count == 1, let colon = value.firstIndex(of: ":") {
            host = String(value[..<colon])
            portText = String(value[value.index(after: colon)...])
        }
        guard allowedHosts.contains(host) else { return nil }
        let port: Int
        if let portText {
            guard let parsed = Int(portText) else { return nil }
            port = parsed
        } else if let defaultPort {
            port = defaultPort
        } else {
            return nil
        }
        guard (1...65_535).contains(port) else { return nil }
        return Endpoint(host: host, port: port)
    }

    // MARK: - Applying the hooks

    /// Writes the onboarding flags into `defaults` when `e2e.onboardingComplete` is set.
    func applyOnboarding(to defaults: UserDefaults = .standard) {
        guard let done = onboardingComplete else { return }
        defaults.set(done, forKey: "flightrisk_onboarding_complete")
        defaults.set(done, forKey: "flightrisk_privacy_notice_acknowledged")
    }

    /// Saves the ground address and key through the app's own validation and key store.
    /// Returns the keys that were refused. The app's address policy still applies.
    @discardableResult
    func applyGround(defaults: UserDefaults = .standard, keyStore: GroundKeyStore = KeychainGroundKeyStore()) -> [String] {
        var refused: [String] = []
        if let groundUrl {
            switch GroundAddress.validate(groundUrl) {
            case let .success(endpoint): GroundConnectionSettings(defaults: defaults).address = endpoint.description
            case .failure: refused.append(Self.groundUrlKey)
            }
        }
        if let groundKey {
            do { try keyStore.saveKey(groundKey) } catch { refused.append(Self.groundKeyKey) }
        }
        return refused
    }

    /// Loads `e2e.targetFixture`: an image file, decoded with ImageIO. Nil when the key is
    /// unset, the file is missing or it is not an image.
    func loadTargetFixture() -> CGImage? {
        guard let path = targetFixture else { return nil }
        let url = URL(fileURLWithPath: path)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }
}
#endif
