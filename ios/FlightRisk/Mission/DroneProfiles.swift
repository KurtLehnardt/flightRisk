import DroneLinks
import Foundation
import MissionCore

enum DroneType: String, Codable, Equatable {
    case tello
    case mavlink

    var profile: String { self == .tello ? PhoneParams.profileTello : PhoneParams.profileGeneric }
    var iconKey: String { self == .tello ? "tello" : "multirotor" }
}

/// A drone the user added on the Drones screen. `address` is the `host:port` of a MAVLink drone and empty for a Tello.
struct DroneProfile: Codable, Equatable {
    var id: String
    var type: DroneType
    var name: String
    var address: String = ""
}

/// The saved drone list: what the user added, so the Drones screen is the same after a restart.
protocol DroneProfileStore: AnyObject {
    func load() -> [DroneProfile]
    func save(_ profiles: [DroneProfile])
}

/// A file `drone-profiles.json` inside the mission log directory. "Delete mission logs" deletes that whole directory,
/// so the saved drones go with the logs.
final class FileDroneProfileStore: DroneProfileStore {
    static let fileName = "drone-profiles.json"
    private let url: URL

    init(url: URL) { self.url = url }

    func load() -> [DroneProfile] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([DroneProfile].self, from: data)) ?? []
    }

    func save(_ profiles: [DroneProfile]) {
        guard let data = try? JSONEncoder().encode(profiles) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}

final class MemoryDroneProfileStore: DroneProfileStore {
    var profiles: [DroneProfile]

    init(_ profiles: [DroneProfile] = []) { self.profiles = profiles }

    func load() -> [DroneProfile] { profiles }
    func save(_ profiles: [DroneProfile]) { self.profiles = profiles }
}
