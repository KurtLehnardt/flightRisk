import Foundation

/// The few mission settings that outlive the process: which mode the app is in, and whether the height cap warning
/// is hidden. The cap itself is never stored: it is back on for every new mission.
protocol MissionSettings: AnyObject {
    /// True for "Fly from this phone", false for "Use a ground station".
    var phoneMode: Bool { get set }
    /// True once the user chose "Never show this again" on the cap warning.
    var capWarningHidden: Bool { get set }
}

/// `MissionSettings` over a `UserDefaults` suite. Until the user picks a mode, the app flies from the phone unless a
/// ground station address is already saved.
final class UserDefaultsMissionSettings: MissionSettings {
    static let phoneModeKey = "flightrisk_mission_phone_mode"
    static let capWarningHiddenKey = "flightrisk_mission_cap_warning_hidden"

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var phoneMode: Bool {
        get {
            if defaults.object(forKey: Self.phoneModeKey) != nil { return defaults.bool(forKey: Self.phoneModeKey) }
            return GroundConnectionSettings(defaults: defaults).address == nil
        }
        set { defaults.set(newValue, forKey: Self.phoneModeKey) }
    }

    var capWarningHidden: Bool {
        get { defaults.bool(forKey: Self.capWarningHiddenKey) }
        set { defaults.set(newValue, forKey: Self.capWarningHiddenKey) }
    }
}

/// In-memory settings for tests.
final class MemoryMissionSettings: MissionSettings {
    var phoneMode: Bool
    var capWarningHidden: Bool

    init(phoneMode: Bool = true, capWarningHidden: Bool = false) {
        self.phoneMode = phoneMode
        self.capWarningHidden = capWarningHidden
    }
}
