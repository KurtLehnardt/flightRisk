import DroneLinks
import Foundation
import MissionCore

/// Connects one saved drone to the runner. A fake stands in for it in tests, so no test touches a drone network.
protocol DroneLinker: Sendable {
    /// Returns true when the drone linked. Never throws.
    func connect(runner: MissionRunner, profile: DroneProfile, videoPort: Int) async -> Bool
}

/// The real linker. Every socket it opens takes the drone parameters of `DroneNetwork` (Wi-Fi only, no cellular).
struct LiveDroneLinker: DroneLinker {
    /// The address a Tello answers on once the phone has joined its Wi-Fi.
    static let telloHost = "192.168.10.1"

    func connect(runner: MissionRunner, profile: DroneProfile, videoPort: Int) async -> Bool {
        switch profile.type {
        case .tello:
            return await runner.addTello(id: profile.id, config: TelloConfig(host: Self.telloHost))
        case .mavlink:
            guard case .host(let host, let port)? = MavAddress.parse(profile.address),
                  let transport = UdpMavTransport.host(host, port: port)
            else { return false }
            guard case .ok = await runner.addMavlink(id: profile.id, transport: transport) else { return false }
            _ = await runner.startMavlinkVideo(id: profile.id, port: videoPort)
            return true
        }
    }
}

/// The UDP port the video of the `index`th MAVLink drone is expected on (the usual RTP port, one more per drone).
func mavlinkVideoPort(_ index: Int) -> Int { 5600 + max(0, index) }
