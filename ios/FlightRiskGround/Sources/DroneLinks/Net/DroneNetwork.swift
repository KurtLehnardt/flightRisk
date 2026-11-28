import Foundation
import Network

/// The seam through which every drone connection gets its parameters. Drone traffic must use
/// Wi-Fi only and never fall back to cellular, so the core builds all drone `NWParameters` here.
public enum DroneNetwork {
    /// UDP parameters for a drone link: Wi-Fi required, cellular prohibited, no expensive paths.
    public static func udpParameters() -> NWParameters {
        apply(to: NWParameters.udp)
    }

    /// TCP parameters for a drone link (test-only transports). Same interface rules as UDP.
    public static func tcpParameters() -> NWParameters {
        apply(to: NWParameters.tcp)
    }

    /// Applies the drone interface rules to existing parameters.
    public static func apply(to parameters: NWParameters) -> NWParameters {
        parameters.requiredInterfaceType = .wifi
        parameters.prohibitedInterfaceTypes = [.cellular]
        parameters.prohibitExpensivePaths = true
        return parameters
    }
}
