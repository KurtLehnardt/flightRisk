import Foundation
import MissionCore

/// The Tello tuning values. They come from the FACT and READ_ONLY registry rows and from module constants of
/// `flightrisk/drone/tello.py`, and they are never shown to a user: nothing outside the Tello adapter reads
/// this type.
public struct TelloParams: Equatable, Sendable {
    public var moveMinCm = 20
    public var moveMaxCm = 500
    public var commandReplyTimeoutMs: Int64 = 7_000
    public var takeoffReplyTimeoutMs: Int64 = 20_000
    public var takeoffLateMs: Int64 = 10_000
    public var settleSamples = 5
    public var settleToleranceCm = 10
    public var settleTimeoutMs: Int64 = 5_000
    public var stateFreshMs: Int64 = 500
    public var settleMinGapMs: Int64 = 50
    public var settleBurstGapMs: Int64 = 10
    public var groundHeightCm = 10
    public var groundTofCm = 30
    public var tofOutOfRangeCm = 6553
    public var descentClearanceCm = 50
    public var refusalRetries = 2
    public var refusalHoldMs: Int64 = 2_500
    public var refusalsPerFlight = 2
    public var keepaliveIntervalMs: Int64 = 10_000
    public var landAttempts = 3
    public var linkLossMs: Int64 = 3_000

    public init() {}

    var settle: SettleParams {
        SettleParams(
            samples: settleSamples, toleranceCm: settleToleranceCm, timeoutMs: settleTimeoutMs, freshMs: stateFreshMs,
            minGapMs: settleMinGapMs, burstGapMs: settleBurstGapMs, groundHeightCm: groundHeightCm,
            groundTofCm: groundTofCm, tofOutOfRangeCm: tofOutOfRangeCm
        )
    }

    private static func telloNumber(_ id: String) -> Double {
        guard let row = PhoneParams.rowsById[id], case .num(let value)? = row.defaults[PhoneParams.profileTello] else {
            preconditionFailure("The registry has no Tello number for \(id)")
        }
        return value
    }

    /// The registry's `envelope.ceiling_cm` for the Tello profile.
    public static func defaultCeilingCm() -> Int { Int(telloNumber("envelope.ceiling_cm")) }

    /// The values of the registry's `tello` profile; move limits and SDK timings are module constants.
    public static func fromRegistry() -> TelloParams {
        var p = TelloParams()
        p.takeoffReplyTimeoutMs = Int64(telloNumber("takeoff.reply_timeout_s") * 1000)
        p.takeoffLateMs = Int64(telloNumber("takeoff.late_s") * 1000)
        p.settleSamples = Int(telloNumber("takeoff.settle_samples"))
        p.settleToleranceCm = Int(telloNumber("takeoff.settle_tolerance_cm"))
        p.settleTimeoutMs = Int64(telloNumber("takeoff.settle_timeout_s") * 1000)
        p.groundHeightCm = Int(telloNumber("tello.ground_height_cm"))
        p.groundTofCm = Int(telloNumber("tello.ground_tof_cm"))
        p.descentClearanceCm = Int(telloNumber("takeoff.descent_clearance_cm"))
        p.refusalRetries = Int(telloNumber("takeoff.refusal_retries"))
        p.refusalHoldMs = Int64(telloNumber("takeoff.refusal_hold_s") * 1000)
        p.refusalsPerFlight = Int(telloNumber("tello.refusals_per_flight"))
        p.keepaliveIntervalMs = Int64(PhoneParams.telloKeepaliveS) * 1000
        p.linkLossMs = Int64(telloNumber("link.loss_detect_s") * 1000)
        return p
    }
}

/// The inputs of the settle guard that vary with the registry (the case file's `params`).
public struct SettleParams: Equatable, Sendable {
    public var samples: Int
    public var toleranceCm: Int
    public var timeoutMs: Int64
    public var freshMs: Int64
    public var minGapMs: Int64
    public var burstGapMs: Int64
    public var groundHeightCm: Int
    public var groundTofCm: Int
    public var tofOutOfRangeCm: Int
}

/// One state packet with the monotonic time it arrived at. `h` and `tof` are nil when absent.
public struct StateReading: Equatable, Sendable {
    public var atMs: Int64
    public var h: Int?
    public var tof: Int?

    public init(atMs: Int64, h: Int?, tof: Int?) {
        self.atMs = atMs
        self.h = h
        self.tof = tof
    }
}

public enum TakeoffReplyDecision: Equatable, Sendable {
    case settle
    case land(reason: String)
}

public enum SettleDecision: Equatable, Sendable {
    case settled(h: Int, tof: Int?)
    case wait(reason: String)
    case land(reason: String)
}

public enum SlotDecision: Equatable, Sendable {
    case none
    case move(direction: String, distanceCm: Int)
    case land(reason: String)
}

public enum RefusalStep: String, Sendable {
    case slot
    case lane
    case `return`
}

public enum RefusalDecision: Equatable, Sendable {
    case retry(holdMs: Int64, flightRefusals: Int)
    case land(reason: String, flightRefusals: Int)

    public var flightRefusals: Int {
        switch self {
        case .retry(_, let count), .land(_, let count): return count
        }
    }
}

/// One step of the way back: a move, or the final land.
public enum ReturnStep: Equatable, Sendable {
    case move(direction: String, distanceCm: Int)
    case land
}

public enum LandOutcome: String, Sendable {
    case ok
    case refused
    case timeout
}

/// The pure guards of the Tello adapter (spec section 5.2), ported from `flight_guards.py`, `tello.py`
/// (`settled_height`) and `lane_flight.py` and pinned by `tello_scenarios.json`.
public enum TelloGuards {
    private static let transientRefusals: Set<String> = ["error no valid imu", "error not joystick"]

    /// Whether a reply is an acknowledgement.
    public static func isOk(_ reply: String?) -> Bool {
        guard let reply else { return false }
        return reply.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "ok"
    }

    /// Lower case, with runs of whitespace collapsed, so refusals compare regardless of case and spacing.
    public static func normalizeReply(_ reply: String) -> String {
        reply.lowercased().split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    public static func takeoffReply(reply: String?, replyAfterMs: Int64, lateMs: Int64) -> TakeoffReplyDecision {
        if reply == nil { return .land(reason: "takeoff_timeout") }
        if !isOk(reply) { return .land(reason: "takeoff_refused") }
        if replyAfterMs > lateMs { return .land(reason: "takeoff_late") }
        return .settle
    }

    private static func tofValid(_ tof: Int?) -> Bool {
        if let tof { return tof > 0 }
        return false
    }

    private static func lifted(_ reading: StateReading, _ params: SettleParams) -> Bool {
        guard let h = reading.h, h > params.groundHeightCm else { return false }
        if tofValid(reading.tof), let tof = reading.tof, tof <= params.groundTofCm { return false }
        return true
    }

    public static func settle(_ params: SettleParams, sinceMs: Int64, nowMs: Int64, packets: [StateReading]) -> SettleDecision {
        let readings = packets.filter { $0.h != nil && $0.atMs > sinceMs && $0.atMs <= nowMs }
        if let reject = settleReject(params, nowMs: nowMs, readings: readings) {
            if nowMs - sinceMs >= params.timeoutMs { return .land(reason: "unsettled") }
            return .wait(reason: reject)
        }
        let window = Array(readings.suffix(params.samples))
        let tofs = window.map(\.tof)
        let usable = tofs.allSatisfy { tofValid($0) && $0! < params.tofOutOfRangeCm }
        return .settled(h: window.last!.h!, tof: usable ? tofs.map { $0! }.min() : nil)
    }

    private static func settleReject(_ params: SettleParams, nowMs: Int64, readings: [StateReading]) -> String? {
        if params.samples < 1 || readings.count < params.samples { return "too_few" }
        let window = Array(readings.suffix(params.samples))
        if nowMs - window.last!.atMs > params.freshMs { return "stale" }
        var gaps: [Int64] = []
        for i in 1..<max(window.count, 1) { gaps.append(window[i].atMs - window[i - 1].atMs) }
        if gaps.contains(where: { $0 > params.freshMs }) { return "gap" }
        if gaps.contains(where: { $0 < params.burstGapMs }) { return "burst" }
        if window.last!.atMs - window.first!.atMs < Int64(params.samples - 1) * params.minGapMs { return "span" }
        if !window.allSatisfy({ lifted($0, params) }) { return "not_lifted" }
        let heights = window.map { $0.h! }
        if heights.max()! - heights.min()! > params.toleranceCm { return "h_drift" }
        let tofs = window.map(\.tof)
        if tofs.allSatisfy({ tofValid($0) && $0! < params.tofOutOfRangeCm }) {
            let values = tofs.map { $0! }
            if values.max()! - values.min()! > params.toleranceCm { return "tof_drift" }
        }
        return nil
    }

    public static func slotMove(
        h: Int, tof: Int?, slotCm: Int, ceilingCm: Int, minMoveCm: Int, maxMoveCm: Int, clearanceCm: Int,
        tofOutOfRangeCm: Int = 6553
    ) -> SlotDecision {
        let delta = slotCm - h
        if abs(delta) < minMoveCm { return .none }
        if delta > 0 {
            if h + delta > ceilingCm { return .land(reason: "ceiling") }
            return .move(direction: "up", distanceCm: min(delta, maxMoveCm))
        }
        let distance = -delta
        guard tofValid(tof), let tof, tof < tofOutOfRangeCm, distance <= tof - clearanceCm else {
            return .land(reason: "descent_clearance")
        }
        return .move(direction: "down", distanceCm: min(distance, maxMoveCm))
    }

    public static func refusal(
        reply: String, step: RefusalStep, retriesDone: Int, flightRefusalsBefore: Int, refusalRetries: Int,
        refusalsPerFlight: Int, refusalHoldMs: Int64
    ) -> RefusalDecision {
        if !transientRefusals.contains(normalizeReply(reply)) {
            return .land(reason: "refused", flightRefusals: flightRefusalsBefore)
        }
        let count = flightRefusalsBefore + 1
        if step != .slot { return .land(reason: "not_retried", flightRefusals: count) }
        if retriesDone >= refusalRetries { return .land(reason: "retries_used", flightRefusals: count) }
        if count > refusalsPerFlight { return .land(reason: "flight_cap", flightRefusals: count) }
        return .retry(holdMs: refusalHoldMs, flightRefusals: count)
    }

    /// The way back to the takeoff point: x first, then y, each split as evenly as possible into moves of at most
    /// `maxMoveCm`. An axis under `minMoveCm` overshoots by `minMoveCm` and comes back. Ends with the land.
    public static func returnMoves(
        xCm: Int, yCm: Int, homeXCm: Int, homeYCm: Int, minMoveCm: Int, maxMoveCm: Int
    ) -> [ReturnStep] {
        var steps: [ReturnStep] = []
        axis(homeXCm - xCm, "right", "left", minMoveCm, maxMoveCm, &steps)
        axis(homeYCm - yCm, "forward", "back", minMoveCm, maxMoveCm, &steps)
        steps.append(.land)
        return steps
    }

    private static func axis(
        _ delta: Int, _ positive: String, _ negative: String, _ minMoveCm: Int, _ maxMoveCm: Int, _ out: inout [ReturnStep]
    ) {
        if delta == 0 { return }
        let forward = delta > 0 ? positive : negative
        let backward = delta > 0 ? negative : positive
        let distance = abs(delta)
        if distance < minMoveCm {
            out.append(.move(direction: forward, distanceCm: distance + minMoveCm))
            out.append(.move(direction: backward, distanceCm: minMoveCm))
            return
        }
        let parts = (distance + maxMoveCm - 1) / maxMoveCm
        let base = distance / parts
        let extra = distance % parts
        for i in 0..<parts { out.append(.move(direction: forward, distanceCm: base + (i < extra ? 1 : 0))) }
    }

    public static func keepaliveDue(nowMs: Int64, lastSentMs: Int64, intervalMs: Int64, busy: Bool) -> Bool {
        !busy && nowMs - lastSentMs >= intervalMs
    }

    /// The outcome of a land that sent up to `attempts` commands and read `replies` (nil is no answer).
    public static func landOutcome(attempts: Int, replies: [String?]) -> (sends: Int, outcome: LandOutcome) {
        var sends = 0
        var last: String?
        while sends < attempts {
            last = sends < replies.count ? replies[sends] : nil
            sends += 1
            if isOk(last) { return (sends, .ok) }
        }
        return (sends, last == nil ? .timeout : .refused)
    }

    /// Whether a reply can never answer a flight command: empty, unprintable, "unknown command", or the late
    /// answer to a read command such as `temp?` or `battery?`.
    public static func isStrayReply(_ reply: String) -> Bool {
        let trimmed = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || reply.lowercased().hasPrefix("unknown command") { return true }
        let range = NSRange(reply.startIndex..., in: reply)
        if queryReplies.contains(where: { $0.firstMatch(in: reply, options: [.anchored], range: range)?.range == range }) {
            return true
        }
        return trimmed.unicodeScalars.contains { $0 == "\u{FFFD}" || $0.properties.generalCategory == .control }
    }

    private static let queryReplies: [NSRegularExpression] = [
        "\\s*-?\\d+\\s*~\\s*-?\\d+\\s*C?\\s*",
        "\\s*-?\\d+(?:\\.\\d+)?\\s*(?:dm|cm|mm|m|s|%|c)?\\s*",
        "\\s*(?:[a-z]+\\s*:\\s*-?\\d+(?:\\.\\d+)?\\s*;\\s*)+",
    ].map { try! NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }
}
