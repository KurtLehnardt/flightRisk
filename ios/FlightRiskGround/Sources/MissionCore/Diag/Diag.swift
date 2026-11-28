import Foundation

// The diagnostics facade of the phone mission core (docs/design/phone-mission/diagnostics.md).
//
// Core and app code log only through `Diag`. A call costs one level check when its level is off:
// the fields are an autoclosure evaluated only when the record will be built. The facade stamps
// the record envelope and hands it to the installed `DiagPipeline`; the pipeline (task L4)
// scrubs, rate-limits, keeps the local ring and feeds the uploader. Nothing here blocks or throws.

/// Log levels, in increasing severity. A threshold lets a record through when its level is at least the threshold.
public enum DiagLevel: Int, Comparable, Sendable, CaseIterable {
    case debug = 0
    case info = 1
    case error = 2

    public var code: String {
        switch self {
        case .debug: return "d"
        case .info: return "i"
        case .error: return "e"
        }
    }

    public init?(code: String) {
        guard let level = DiagLevel.allCases.first(where: { $0.code == code }) else { return nil }
        self = level
    }

    /// True when a record at `level` passes this threshold.
    public func allows(_ level: DiagLevel) -> Bool { level.rawValue >= rawValue }

    public static func < (a: DiagLevel, b: DiagLevel) -> Bool { a.rawValue < b.rawValue }
}

/// The user's "Log detail" setting and the threshold each choice means.
public enum DiagDetail: String, Sendable, CaseIterable {
    case errors
    case normal
    case detailed

    public var threshold: DiagLevel {
        switch self {
        case .errors: return .error
        case .normal: return .info
        case .detailed: return .debug
        }
    }
}

/// A field value. Literals work directly: `["drone": "d1", "seq": 7, "ok": true, "lat": 47.1]`.
public indirect enum DiagValue: Equatable, Sendable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    /// Raw bytes. The scrubber always replaces them; they never reach a log.
    case bytes(Data)
    case array([DiagValue])
    case object([String: DiagValue])
}

extension DiagValue: ExpressibleByNilLiteral, ExpressibleByBooleanLiteral, ExpressibleByIntegerLiteral,
    ExpressibleByFloatLiteral, ExpressibleByStringLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral
{
    public init(nilLiteral: ()) { self = .null }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(integerLiteral value: Int) { self = .int(value) }
    public init(floatLiteral value: Double) { self = .double(value) }
    public init(stringLiteral value: String) { self = .string(value) }
    public init(arrayLiteral elements: DiagValue...) { self = .array(elements) }
    public init(dictionaryLiteral elements: (String, DiagValue)...) {
        var out: [String: DiagValue] = [:]
        for (k, v) in elements { out[k] = v }
        self = .object(out)
    }
}

public typealias DiagFields = [String: DiagValue]

/// One diagnostics record before scrubbing.
public struct DiagRecord: Equatable, Sendable {
    public var v: Int = 1
    public var ts: Int64
    public var lvl: DiagLevel
    public var ev: String
    public var cid: String?
    public var seq: Int64
    public var sess: String
    public var app: String
    public var plat: String
    public var f: DiagFields

    public init(ts: Int64, lvl: DiagLevel, ev: String, cid: String?, seq: Int64, sess: String, app: String, plat: String, f: DiagFields) {
        self.ts = ts
        self.lvl = lvl
        self.ev = ev
        self.cid = cid
        self.seq = seq
        self.sess = sess
        self.app = app
        self.plat = plat
        self.f = f
    }

    /// The record as compact JSON with sorted keys, the shape of the local ring and the uploads.
    public func json() -> String {
        let envelope: DiagFields = [
            "v": .int(v), "ts": .int(Int(ts)), "lvl": .string(lvl.code), "ev": .string(ev),
            "cid": cid.map { .string($0) } ?? .null, "seq": .int(Int(seq)), "sess": .string(sess),
            "app": .string(app), "plat": .string(plat), "f": .object(f),
        ]
        return DiagJSON.encode(.object(envelope))
    }
}

/// Compact JSON with sorted keys: raw UTF-8, an unescaped slash, short escapes for the usual
/// control characters and \u00XX (lowercase) for the rest. Non-finite numbers become null.
public enum DiagJSON {
    public static let binary = "[redacted:binary]"

    public static func encode(_ value: DiagValue) -> String {
        var out = ""
        write(value, into: &out)
        return out
    }

    private static func write(_ value: DiagValue, into out: inout String) {
        switch value {
        case .null: out += "null"
        case let .bool(b): out += b ? "true" : "false"
        case let .int(i): out += String(i)
        case let .double(d): out += d.isFinite ? number(d) : "null"
        case let .string(s): string(s, into: &out)
        case .bytes: string(binary, into: &out)
        case let .array(items):
            out += "["
            for (n, item) in items.enumerated() {
                if n > 0 { out += "," }
                write(item, into: &out)
            }
            out += "]"
        case let .object(map):
            out += "{"
            for (n, key) in map.keys.sorted().enumerated() {
                if n > 0 { out += "," }
                string(key, into: &out)
                out += ":"
                write(map[key]!, into: &out)
            }
            out += "}"
        }
    }

    private static func number(_ d: Double) -> String {
        if d == d.rounded(), abs(d) < 1e15 { return String(format: "%.1f", d) }
        return "\(d)"
    }

    private static func string(_ s: String, into out: inout String) {
        out += "\""
        for scalar in s.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        out += "\""
    }
}

/// Where records go once the facade has built them. Implementations never block the caller.
public protocol DiagPipeline: AnyObject, Sendable {
    func submit(_ record: DiagRecord)
}

/// Drops everything. Installed until the app installs a real pipeline.
public final class NoDiagPipeline: DiagPipeline {
    public init() {}
    public func submit(_ record: DiagRecord) {}
}

/// A pipeline that keeps every record in memory, for tests in any target.
public final class InMemoryDiagPipeline: DiagPipeline, @unchecked Sendable {
    private let lock = NSLock()
    private var list: [DiagRecord] = []

    public init() {}

    public func submit(_ record: DiagRecord) {
        lock.lock()
        list.append(record)
        lock.unlock()
    }

    public var records: [DiagRecord] {
        lock.lock()
        defer { lock.unlock() }
        return list
    }

    public var events: [String] { records.map(\.ev) }

    public func clear() {
        lock.lock()
        list.removeAll()
        lock.unlock()
    }
}

/// Wall and monotonic time. Tests inject a fake.
public protocol DiagClock: Sendable {
    func nowMs() -> Int64
    func monoNanos() -> UInt64
}

public struct SystemDiagClock: DiagClock {
    public init() {}
    public func nowMs() -> Int64 { Int64((Date().timeIntervalSince1970 * 1000).rounded(.down)) }
    public func monoNanos() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
}

/// What the facade stamps on every record.
public struct DiagConfig: Sendable {
    public var app: String
    public var plat: String
    /// Random per launch.
    public var session: String
    /// Module names whose frames are kept in error stacks.
    public var appModules: Set<String>

    public init(app: String, plat: String = "ios", session: String = DiagIds.newId(), appModules: Set<String> = ["FlightRisk", "MissionCore", "DroneLinks", "MissionUI"]) {
        self.app = app
        self.plat = plat
        self.session = session
        self.appModules = appModules
    }
}

/// Random ids: 64 bits as 16 lowercase hex characters.
public enum DiagIds {
    public static func newId(_ next: () -> UInt64 = { UInt64.random(in: .min ... .max) }) -> String {
        let hex = String(next(), radix: 16)
        return String(repeating: "0", count: 16 - hex.count) + hex
    }

    public static func isValid(_ id: String) -> Bool {
        id.count == 16 && id.unicodeScalars.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) }
    }
}

/// The correlation id of the enclosing `Diag.action`, carried by the task and its child tasks.
public enum DiagContext {
    @TaskLocal public static var cid: String?
}

/// Event names from tests/fixtures/diag/events.json. A test keeps the two lists equal.
public enum DiagEvent {
    public static let uiAction = "ui.action"
    public static let fnEnter = "fn.enter"
    public static let fnExit = "fn.exit"
    public static let machineTransition = "machine.transition"
    public static let missionState = "mission.state"
    public static let missionStart = "mission.start"
    public static let missionEnd = "mission.end"
    public static let missionLandAll = "mission.land_all"
    public static let preflightResult = "preflight.result"
    public static let alert = "alert"
    public static let droneTx = "drone.tx"
    public static let droneRx = "drone.rx"
    public static let linkLost = "link.lost"
    public static let linkRestored = "link.restored"
    public static let timerStart = "timer.start"
    public static let timerFire = "timer.fire"
    public static let timerCancel = "timer.cancel"
    public static let retry = "retry"
    public static let netChange = "net.change"
    public static let error = "error"
    public static let refusal = "refusal"
    public static let failsafe = "failsafe"
    public static let diagDropped = "diag.dropped"
    public static let diagUpload = "diag.upload"
    public static let diagConsent = "diag.consent"
    public static let diagLevel = "diag.level"

    public static let all: Set<String> = [
        uiAction, fnEnter, fnExit, machineTransition, missionState, missionStart, missionEnd, missionLandAll,
        preflightResult, alert, droneTx, droneRx, linkLost, linkRestored, timerStart, timerFire, timerCancel,
        retry, netChange, error, refusal, failsafe, diagDropped, diagUpload, diagConsent, diagLevel,
    ]
}

/// The facade's state, behind one lock.
private final class DiagState: @unchecked Sendable {
    let lock = NSLock()
    var gate: DiagLevel?
    var pipeline: DiagPipeline = NoDiagPipeline()
    var config = DiagConfig(app: "unknown", session: "0000000000000000")
    var clock: DiagClock = SystemDiagClock()
    var nextId: @Sendable () -> UInt64 = { UInt64.random(in: .min ... .max) }
    var seq: Int64 = 0
    var fieldErrors = 0

    static let shared = DiagState()
}

/// The logging facade. Install a pipeline once at startup; until then every call is a no-op.
public enum Diag {
    public static let stackMaxFrames = 30

    private static var state: DiagState { DiagState.shared }

    /// Starts logging into `pipeline` at `threshold`. Calling it again replaces everything and restarts the sequence.
    public static func install(
        pipeline: DiagPipeline,
        config: DiagConfig,
        threshold: DiagLevel = .info,
        clock: DiagClock = SystemDiagClock(),
        random: @escaping @Sendable () -> UInt64 = { UInt64.random(in: .min ... .max) }
    ) {
        let s = state
        s.lock.lock()
        s.pipeline = pipeline
        s.config = config
        s.clock = clock
        s.nextId = random
        s.seq = 0
        s.fieldErrors = 0
        s.gate = threshold
        s.lock.unlock()
    }

    /// Stops logging. Used by tests and by "delete local data" before the pipeline is rebuilt.
    public static func uninstall() {
        let s = state
        s.lock.lock()
        s.gate = nil
        s.pipeline = NoDiagPipeline()
        s.lock.unlock()
    }

    /// The current threshold, or nil when not installed.
    public static var threshold: DiagLevel? {
        let s = state
        s.lock.lock()
        defer { s.lock.unlock() }
        return s.gate
    }

    /// Changes the threshold, for the detail setting. Ignored when not installed.
    public static func setThreshold(_ level: DiagLevel) {
        let s = state
        s.lock.lock()
        if s.gate != nil { s.gate = level }
        s.lock.unlock()
    }

    public static func isOn(_ level: DiagLevel) -> Bool { threshold?.allows(level) == true }

    /// Number of field closures that could not be evaluated. Swift autoclosures cannot throw, so this stays 0; it mirrors Kotlin.
    public static var fieldErrors: Int {
        let s = state
        s.lock.lock()
        defer { s.lock.unlock() }
        return s.fieldErrors
    }

    /// The correlation id of the enclosing action in this task, or nil.
    public static var currentCid: String? { DiagContext.cid }

    public static func d(_ event: String, _ fields: @autoclosure () -> DiagFields = [:]) {
        if isOn(.debug) { emit(.debug, event, fields()) }
    }

    public static func i(_ event: String, _ fields: @autoclosure () -> DiagFields = [:]) {
        if isOn(.info) { emit(.info, event, fields()) }
    }

    public static func e(_ event: String, _ fields: @autoclosure () -> DiagFields = [:]) {
        if isOn(.error) { emit(.error, event, fields()) }
    }

    /// Logs `error` as an `error` record (type, description and the log site's app frames) plus `fields`.
    public static func e(error: Error, _ fields: @autoclosure () -> DiagFields = [:]) {
        guard isOn(.error) else { return }
        var f = errorFields(error)
        for (k, v) in fields() { f[k] = v }
        emit(.error, DiagEvent.error, f)
    }

    /// The `error` fields: the type, the description and up to 30 app frames of the current call stack
    /// (Swift errors carry no stack of their own).
    public static func errorFields(_ error: Error) -> DiagFields {
        [
            "type": .string(String(reflecting: type(of: error))),
            "msg": .string(String(describing: error)),
            "stack": .array(appFrames(Thread.callStackSymbols).map { .string($0) }),
        ]
    }

    /// Frames whose module is an app module, at most 30; the first 3 frames when none is.
    public static func appFrames(_ symbols: [String]) -> [String] {
        let modules = config.appModules
        let app = symbols.filter { line in
            let cols = line.split(separator: " ", omittingEmptySubsequences: true)
            return cols.count > 1 && modules.contains(String(cols[1]))
        }
        let chosen = app.isEmpty ? Array(symbols.prefix(3)) : Array(app.prefix(stackMaxFrames))
        return chosen.map { $0.split(separator: " ", omittingEmptySubsequences: true).dropFirst().joined(separator: " ") }
    }

    private static var config: DiagConfig {
        let s = state
        s.lock.lock()
        defer { s.lock.unlock() }
        return s.config
    }

    /// Logs `fn.enter` and `fn.exit` around `body` when debug is on; otherwise only runs it.
    public static func trace<T>(_ fn: String, _ body: () throws -> T) rethrows -> T {
        guard isOn(.debug) else { return try body() }
        emit(.debug, DiagEvent.fnEnter, ["fn": .string(fn)])
        let start = monoNanos()
        do {
            let result = try body()
            emit(.debug, DiagEvent.fnExit, exitFields(fn: fn, start: start, outcome: "ok", error: nil))
            return result
        } catch {
            emit(.debug, DiagEvent.fnExit, exitFields(fn: fn, start: start, outcome: error is CancellationError ? "cancelled" : "error", error: error))
            throw error
        }
    }

    /// Runs `body` as the user action `name`: a new correlation id stamps every record inside it,
    /// child tasks included, and `ui.action` start and end records carry the duration and the
    /// outcome (ok, error or cancelled). The result or error passes through unchanged.
    public static func action<T>(_ name: String, _ body: () async throws -> T) async rethrows -> T {
        guard threshold != nil else { return try await body() }
        let parent = currentCid
        let cid = newCid()
        return try await DiagContext.$cid.withValue(cid) {
            let start = actionStart(name, parent: parent)
            do {
                let result = try await body()
                actionEnd(name, start: start, outcome: "ok", error: nil)
                return result
            } catch {
                actionEnd(name, start: start, outcome: error is CancellationError ? "cancelled" : "error", error: error)
                throw error
            }
        }
    }

    /// `action` for code that is not async, such as a button handler.
    public static func actionSync<T>(_ name: String, _ body: () throws -> T) rethrows -> T {
        guard threshold != nil else { return try body() }
        let parent = currentCid
        let cid = newCid()
        return try DiagContext.$cid.withValue(cid) {
            let start = actionStart(name, parent: parent)
            do {
                let result = try body()
                actionEnd(name, start: start, outcome: "ok", error: nil)
                return result
            } catch {
                actionEnd(name, start: start, outcome: "error", error: error)
                throw error
            }
        }
    }

    private static func newCid() -> String {
        let s = state
        s.lock.lock()
        let next = s.nextId
        s.lock.unlock()
        return DiagIds.newId(next)
    }

    private static func actionStart(_ name: String, parent: String?) -> UInt64 {
        var f: DiagFields = ["name": .string(name), "phase": "start"]
        if let parent { f["parent_cid"] = .string(parent) }
        i(DiagEvent.uiAction, f)
        return monoNanos()
    }

    private static func actionEnd(_ name: String, start: UInt64, outcome: String, error: Error?) {
        var f: DiagFields = ["name": .string(name), "phase": "end", "dur_ms": .int(millis(since: start)), "outcome": .string(outcome)]
        if let error, outcome == "error" { f["error_type"] = .string(String(reflecting: type(of: error))) }
        i(DiagEvent.uiAction, f)
    }

    private static func exitFields(fn: String, start: UInt64, outcome: String, error: Error?) -> DiagFields {
        var f: DiagFields = ["fn": .string(fn), "dur_ms": .int(millis(since: start)), "outcome": .string(outcome)]
        if let error, outcome == "error" { f["error_type"] = .string(String(reflecting: type(of: error))) }
        return f
    }

    private static func monoNanos() -> UInt64 {
        let s = state
        s.lock.lock()
        defer { s.lock.unlock() }
        return s.clock.monoNanos()
    }

    private static func millis(since start: UInt64) -> Int {
        let now = monoNanos()
        return now >= start ? Int((now - start) / 1_000_000) : 0
    }

    /// Builds the record and hands it to the pipeline.
    private static func emit(_ level: DiagLevel, _ event: String, _ fields: DiagFields) {
        let s = state
        s.lock.lock()
        guard s.gate != nil else {
            s.lock.unlock()
            return
        }
        s.seq += 1
        let record = DiagRecord(
            ts: s.clock.nowMs(), lvl: level, ev: event, cid: DiagContext.cid, seq: s.seq,
            sess: s.config.session, app: s.config.app, plat: s.config.plat, f: fields
        )
        let pipeline = s.pipeline
        s.lock.unlock()
        pipeline.submit(record)
    }
}

/// A batch the uploader hands to a sink: scrubbed records and the install's diagnostics id.
public struct DiagBatch: Sendable {
    public var id: String
    public var records: [DiagRecord]
    public var diagnosticsId: String

    public init(id: String, records: [DiagRecord], diagnosticsId: String) {
        self.id = id
        self.records = records
        self.diagnosticsId = diagnosticsId
    }

    /// The records as JSON Lines.
    public func jsonLines() -> String { records.map { $0.json() + "\n" }.joined() }
}

/// What a sink reports for one batch; the uploader turns it into the next send time.
public enum SinkResult: Equatable, Sendable {
    /// Delivered, or handed to a vendor SDK that owns its own delivery.
    case accepted
    /// Try again later: `status` is nil for a network error; `retryAfter` is the raw header.
    case retry(status: Int?, retryAfter: String?)
    /// Refused for good; the batch is dropped.
    case rejected(status: Int)
}

/// A log destination: Sentry, Firebase Crashlytics or Grafana Loki. Crash capture is installed by the sink when enabled.
public protocol LogSink: AnyObject, Sendable {
    var name: String { get }
    func accept(_ batch: DiagBatch) async -> SinkResult
    func flush() async
    /// Stops the sink; with `purge`, deletes whatever the sink or its SDK still holds on disk.
    func disable(purge: Bool) async
    /// Starts the sink after consent.
    func enable() async
}

public extension LogSink {
    func enable() async {}
}

/// An HTTPS request a sink wants sent, such as a Loki push.
public struct DiagPostRequest: Sendable {
    public var url: URL
    public var headers: [String: String]
    public var body: Data

    public init(url: URL, headers: [String: String], body: Data) {
        self.url = url
        self.headers = headers
        self.body = body
    }
}

public struct DiagPostResponse: Sendable, Equatable {
    public var status: Int
    public var headers: [String: String]

    public init(status: Int, headers: [String: String] = [:]) {
        self.status = status
        self.headers = headers
    }

    /// A header value by case-insensitive name.
    public func header(_ name: String) -> String? {
        headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }
}

/// Sends one request: `URLSession` on the default route, or N3's cellular-only poster when the
/// Wi-Fi has no internet. Throws on a network error.
public protocol DiagPoster: Sendable {
    func post(_ request: DiagPostRequest) async throws -> DiagPostResponse
}
