import DroneLinks
import Foundation
import MissionCore

/// Every string of the phone mission screens. The Android `MissionText.kt` carries the same strings.
/// Titles are at most `maxTitle` characters and hints at most `maxHint`; a unit test holds both caps.
/// Nothing here names a registry parameter id or a drone-specific limit.
public enum MissionText {
    public static let maxTitle = 24
    public static let maxHint = 60

    public static let titleDrones = "Drones"
    public static let titlePlan = "Plan"
    public static let titleCheck = "Check"
    public static let titleFly = "Fly"
    public static let titleDone = "Done"

    public static let hintDrones = "Join the drone's Wi-Fi, then Connect."
    public static let hintPlan = "Point the phone at the search area."
    public static let hintCheck = "Fix every red row to fly."
    public static let hintFly = "Keep FlightRisk open while flying."

    /// One line each, shown on the Drones screen.
    public static let networkHints = [
        "Turn on mobile data before joining the drone Wi-Fi.",
        "If asked, keep the drone Wi-Fi without internet.",
        "Samsung: turn off Switch to mobile data in Intelligent Wi-Fi.",
    ]

    public static let modePhone = "Fly from this phone"
    public static let modeGround = "Use a ground station"

    public static let add = "+ Add"
    public static let addTello = "Add Tello"
    public static let addMavlink = "Add MAVLink drone"
    public static let hostLabel = "host:port"
    public static let connect = "Connect"
    public static let connected = "Connected"
    public static let next = "Next"
    public static let back = "Back"
    public static let checkButton = "Check"
    public static let flyButton = "Fly"
    public static let end = "End (return all)"
    public static let landAll = "Land all"
    public static let noDrones = "No drones yet."
    public static let videoOn = "Video"
    public static let videoOff = "No video"

    public static let width = "Width (m)"
    public static let depth = "Depth (m)"
    public static let height = "Height (m)"
    public static let setDirection = "Set direction"
    public static let directionSet = "Direction set"

    public static let allGood = "Ready"
    public static let floorLabel = "Return at"
    public static let capLabel = "Height cap"
    public static let capOn = "On"
    public static let capOff = "Off"

    public static let alertTitle = "Possible match"
    public static let notThem = "Not them"
    public static let found = "Found"

    public static let exportLog = "Export log"
    public static let newMission = "New mission"
    public static let noFinds = "No finds."

    // Dialogs.
    public static let floorDialogBodySuffix = "The drone may not get home."
    public static let cancel = "Cancel"
    public static let lower = "Lower"
    public static let capWarningTitle = "Height cap off"
    public static let capWarningBody = "The FAA limit is 400 ft (120 m) unless you hold the proper licence."
    public static let dismiss = "Dismiss"
    public static let neverShow = "Never show this again"

    public static func floorDialogTitle(_ pct: Int) -> String { "Return at \(pct) %?" }
    public static func floorLowest(_ pct: Int) -> String { "Lowest is \(pct) %" }
    public static func floorValue(_ pct: Int) -> String { "\(pct) %" }
    public static func droneName(_ number: Int) -> String { "Drone \(number)" }
    public static func battery(_ pct: Int?) -> String { pct.map { "\($0) %" } ?? "--" }
    public static func coverage(_ pct: Int?) -> String { pct.map { "Coverage \($0) %" } ?? "Coverage --" }
    public static func duration(_ seconds: Int64) -> String { String(format: "%d:%02d", seconds / 60, seconds % 60) }
    public static func doneCoverage(_ pct: Int?) -> String { pct.map { "Flown \($0) %" } ?? "Flown --" }
    public static func doneDuration(_ seconds: Int64) -> String { "Time \(duration(seconds))" }

    public static func landResult(name: String, status: LandStatus?) -> String {
        switch status {
        case .sent?: return "\(name): land sent"
        case .acknowledged?: return "\(name): landing"
        case .noAnswer?: return "\(name): no answer"
        case nil: return "\(name): not sent"
        }
    }

    /// The short label of a drone state on a chip.
    public static func stateText(_ state: DroneState) -> String {
        switch state {
        case .linked: return "Linked"
        case .checkFailed: return "Not ready"
        case .ready: return "Ready"
        case .takingOff: return "Taking off"
        case .climbing: return "Climbing"
        case .lane(let index): return "Lane \(index + 1)"
        case .holding: return "Holding"
        case .returning: return "Returning"
        case .landing: return "Landing"
        case .landed: return "Landed"
        case .lost: return "Link lost"
        case .external: return "Other control"
        }
    }

    /// The one-line reason of a preflight problem. `number` is the drone's number on screen. Numbers come from the
    /// problem itself; nothing is hard-coded to a drone type.
    public static func problemText(_ problem: PreflightProblem, number: Int) -> String {
        switch problem {
        case .batteryUnknown: return "Battery unknown"
        case .batteryBelowTakeoff(let pct, let minPct): return "Battery \(pct) %, need \(minPct)"
        case .batteryNotAboveFloor(let pct, let floorPct): return "Battery \(pct) %, return at \(floorPct)"
        case .gpsNo3dFix: return "No GPS fix yet"
        case .gpsFewSatellites(let count, let need): return "GPS \(count.map(String.init) ?? "--") sats, need \(need)"
        case .homeNotSet: return "Home point not set"
        case .homeOffset(let dx, let dy, _): return moveText(dxCm: dx, dyCm: dy, number: number)
        case .tooHot: return "Drone too hot"
        case .temperatureUnknown: return "Temperature unknown"
        case .ceilingAboveLimit(_, let limitCm): return "Plan is higher than the cap (\(Int((Double(limitCm) / 100).rounded())) m)"
        case .altitudeLimitUnknown: return "Height limit unknown"
        case .noLiveVideo: return "No video yet"
        case .failsafe, .gcsActionNotReturn, .gcsTimeoutUnset, .gcsContinuesMission, .gcsSysidMismatch:
            return "Fix the lost-link setting"
        case .unreadable, .returnAltitudeUnreadable, .systemIdUnreadable, .autopilotUnknown:
            return "Could not read the drone"
        default: return "Drone not ready"
        }
    }

    /// "Move drone 2 about 12 m right": the drone moves opposite to its measured offset from the plan point.
    static func moveText(dxCm: Int?, dyCm: Int?, number: Int) -> String {
        guard let dx = dxCm, let dy = dyCm else { return "Move drone \(number) to its start" }
        let horizontal = abs(dx) >= abs(dy)
        let meters = Double(horizontal ? abs(dx) : abs(dy)) / 100.0
        let way = horizontal ? (dx > 0 ? "left" : "right") : (dy > 0 ? "back" : "forward")
        return "Move drone \(number) about \(Int(meters.rounded())) m \(way)"
    }

    /// Every static string the screens can show, for the scan test.
    public static var allStaticStrings: [String] {
        [
            titleDrones, titlePlan, titleCheck, titleFly, titleDone, hintDrones, hintPlan, hintCheck, hintFly,
            modePhone, modeGround, add, addTello, addMavlink, hostLabel, connect, connected, next, back,
            checkButton, flyButton, end, landAll, noDrones, width, depth, height, setDirection, directionSet,
            allGood, floorLabel, capLabel, alertTitle, notThem, found, exportLog, newMission, noFinds,
            floorDialogBodySuffix, cancel, lower, capWarningTitle, capWarningBody, dismiss, neverShow,
        ] + networkHints
    }
}
