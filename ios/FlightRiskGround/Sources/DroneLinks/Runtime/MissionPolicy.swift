import Foundation
import MissionCore

/// The warning-only modal shown when the user removes the altitude cap. It has two buttons and nothing else: no
/// jurisdiction question, no acceptance of responsibility. "Never show this again" is stored by the app; the runner only
/// needs to know that the warning was shown or suppressed (`MissionSetup.capAck`).
public struct CapOffWarning: Equatable, Sendable {
    /// Written to the mission log's `cap_ack` line.
    public static let textVersion = "cap_warning_v1"

    public let title = "Flying above 400 ft"
    public let message =
        "In the United States the FAA limits flights to 400 ft (120 m) above the ground unless the pilot holds the proper licensing."
    public let dismissLabel = "Dismiss"
    public let neverShowLabel = "Never show this again"

    public init() {}
}

/// What removing the altitude cap needs.
public enum CapDecision: Equatable, Sendable {
    /// Show the warning, then continue whichever button is pressed.
    case warn(CapOffWarning)
    /// The user chose "Never show this again" earlier: continue without a modal.
    case proceed
}

public enum AltitudeCapPolicy {
    /// The decision for turning the cap off. `neverShowAgain` is the stored preference.
    public static func removeCap(neverShowAgain: Bool) -> CapDecision {
        neverShowAgain ? .proceed : .warn(CapOffWarning())
    }

    /// The altitude limit of a mission in centimetres. With the cap on it is the cap or a lower known airframe
    /// maximum. With the cap off it is the airframe maximum, or 120 m (`FailsafeCheck.maxFenceAltitudeM`) when the
    /// airframe maximum is unknown, because the autopilot's own fence is checked against it.
    public static func limitCm(capOn: Bool, capCm: Int, airframeMaxCm: Int?) -> Int {
        if let limit = try? AltitudeLimit.limitCm(capOn: capOn, capCm: capCm, airframeMaxCm: airframeMaxCm) { return limit }
        return Int((FailsafeCheck.maxFenceAltitudeM * 100).rounded())
    }
}

/// A return floor change, with the text the confirmation shows.
public struct FloorDecision: Equatable, Sendable {
    public let change: FloorChange
    /// The confirmation to show when `change.result` is `needsConfirmation`, naming the new value.
    public let confirmation: String?
    /// The explanation when `change.result` is `refused`.
    public let refusal: String?
}

public enum FloorPolicy {
    /// The lowest floor a user may confirm: the larger of the registry's lower bound and one above the critical level
    /// (16 % on the development drone, 20 % on others). At the critical level the drone lands where it is.
    public static func lowestPct(profile: String) -> Int {
        let critical = BatteryRules.criticalPct(profile: profile)
        let registryLow = (PhoneParams.rowsById[BatteryRules.returnFloorId]?.bounds[profile] ?? nil).map { Int($0.lo) } ?? 0
        return max(registryLow, BatteryRules.lowestFloorPct(criticalPct: critical))
    }

    public static func decision(profile: String, currentPct: Int, requestedPct: Int, confirmed: Bool) -> FloorDecision {
        let critical = BatteryRules.criticalPct(profile: profile)
        let change = BatteryRules.floorChange(
            currentPct: currentPct, requestedPct: requestedPct, confirmed: confirmed,
            criticalPct: lowestPct(profile: profile) - 1, maxPct: BatteryRules.highestFloorPct(profile: profile))
        switch change.result {
        case .ok:
            return FloorDecision(change: change, confirmation: nil, refusal: nil)
        case .needsConfirmation:
            let text = "Lower the return floor to \(requestedPct)%? The drone will keep flying until its battery reaches "
                + "\(requestedPct)% and then return home. A lower floor leaves less charge for the way back."
            return FloorDecision(change: change, confirmation: text, refusal: nil)
        case .refused:
            var text = requestedPct > change.maxPct
                ? "The return floor can be at most \(change.maxPct)%."
                : "The return floor cannot go below \(change.minPct)%."
            if requestedPct <= critical { text += " At \(critical)% or less the drone lands where it is." }
            return FloorDecision(change: change, confirmation: nil, refusal: text)
        }
    }
}

/// The operator wording of a preflight problem. The checks carry codes and numbers; the words live here. No wording
/// shows a tuning threshold of the development drone.
public enum ProblemText {
    public static func text(_ problem: PreflightProblem) -> String {
        switch problem {
        case .failsafe(let inner):
            return text(inner)
        case .autopilotUnknown:
            return "The flight controller type is not recognized, so its safety settings cannot be checked."
        case .unreadable(let param):
            return "The setting \(param) could not be read from the drone."
        case .fenceDisabled(let param, _):
            return "The drone's own fence is off. Turn it on (\(param))."
        case .fenceTypeNoCircle:
            return "The drone's fence needs the circle type switched on."
        case .fenceTypeNoAltMax:
            return "The drone's fence needs the maximum-altitude type switched on."
        case .actionNotAllowed(let param, _, _):
            return "The drone's reaction set in \(param) must land or return home."
        case .fenceInsideGeofence(_, _, let needM):
            return "The drone's own fence is too close. It needs a radius of at least \(Int(needM.rounded())) m."
        case .fenceUnset:
            return "The drone's own fence distance is not set."
        case .altitudeFenceOutOfRange(_, _, _, let maxM):
            return "The drone's altitude fence must sit above the planned ceiling and at most \(Int(maxM.rounded())) m."
        case .altitudeFrameNotAboveHome:
            return "The drone's altitude fence must be measured above home."
        case .lowBatteryThresholdUnset:
            return "The drone's low-battery threshold is not set."
        case .armVoltageUnset:
            return "The drone's arming voltage is not set."
        case .returnAltitudeUnreadable:
            return "The drone's return altitude could not be read."
        case .returnAboveSlot(_, _, let slotM):
            return "The drone's own return altitude is above its flight height of \(Int(slotM.rounded())) m. Lower it."
        case .systemIdUnreadable:
            return "The drone's system id could not be read."
        case .systemIdMismatch:
            return "The drone's system id is not the one this plan expects."
        case .gcsActionNotReturn:
            return "If this phone loses the drone, it must return home. Change the drone's connection-loss reaction to return."
        case .gcsTimeoutUnset:
            return "The drone's connection-loss timeout is not set."
        case .gcsContinuesMission:
            return "The drone would keep flying its mission when this phone is lost. Change its connection-loss reaction to return."
        case .gcsSysidMismatch:
            return "The drone listens for a different ground-station id than this phone uses."
        case .batteryUnknown:
            return "The battery level is not known yet."
        case .batteryBelowTakeoff(let pct, let minPct):
            return "The battery is at \(pct)%. Charge it to at least \(minPct)% before flying."
        case .batteryNotAboveFloor(let pct, let floorPct):
            return "The battery is at \(pct)%, which is not above the return floor of \(floorPct)%."
        case .gpsNo3dFix:
            return "The drone has no GPS lock yet."
        case .gpsFewSatellites(let count, let need):
            return "The drone sees \(count ?? 0) GPS satellites and needs \(need)."
        case .homeNotSet:
            return "The drone has not set its home point yet."
        case .homeOffset(let dx, let dy, _):
            guard let dx, let dy else { return "The drone's home point is not known, so its place cannot be checked." }
            return "Move the drone about \(moveWords(dx: dx, dy: dy)) to its takeoff point."
        case .noLiveVideo:
            return "No drone is sending live video. The search needs it."
        case .tooHot:
            return "The drone is too hot to take off. Let it cool down."
        case .temperatureUnknown:
            return "The drone has not reported its temperature yet, so it cannot take off. Wait a moment, then check again."
        case .altitudeLimitUnknown:
            return "The altitude limit for this drone could not be worked out."
        case .ceilingAboveLimit(let ceilingCm, let limitCm):
            return "The planned ceiling of \(ceilingCm / 100) m is above the altitude limit of \(limitCm / 100) m."
        }
    }

    /// "12 m right", "5 m forward and 3 m left": the offset to move, in the plan frame (x right, y forward).
    static func moveWords(dx: Int, dy: Int) -> String {
        var parts: [String] = []
        if abs(dy) >= 50 { parts.append("\(Int((Double(abs(dy)) / 100).rounded())) m \(dy > 0 ? "forward" : "back")") }
        if abs(dx) >= 50 { parts.append("\(Int((Double(abs(dx)) / 100).rounded())) m \(dx > 0 ? "right" : "left")") }
        return parts.isEmpty ? "a little" : parts.joined(separator: " and ")
    }
}
