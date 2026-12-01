import CoreLocation
import Foundation

/// A place on Earth in degrees.
struct Spot: Equatable {
    var lat: Double
    var lon: Double
}

/// Where the phone is and which way it points. A fake stands in for it in tests.
@MainActor
protocol PhoneBearings: AnyObject {
    /// The compass bearing of the direction the phone points, in [0, 360). North when the phone has no compass.
    func headingDeg() async -> Double
    /// The phone's position, or nil when none is known.
    func position() async -> Spot?
}

/// The phone's compass and Core Location. The phone is held upright with its back camera toward the search area, so
/// the pointing direction is the heading Core Location reports for the device.
@MainActor
final class CoreLocationBearings: NSObject, PhoneBearings, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private let waitNs: UInt64

    init(waitMs: UInt64 = 1_500) {
        waitNs = waitMs * 1_000_000
        super.init()
        manager.delegate = self
    }

    func headingDeg() async -> Double {
        guard CLLocationManager.headingAvailable() else { return 0 }
        manager.startUpdatingHeading()
        defer { manager.stopUpdatingHeading() }
        for _ in 0..<10 {
            if let heading = manager.heading {
                let value = heading.trueHeading >= 0 ? heading.trueHeading : heading.magneticHeading
                return (value.truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360)
            }
            try? await Task.sleep(nanoseconds: waitNs / 10)
        }
        return 0
    }

    func position() async -> Spot? {
        if manager.authorizationStatus == .notDetermined { manager.requestWhenInUseAuthorization() }
        manager.startUpdatingLocation()
        defer { manager.stopUpdatingLocation() }
        for _ in 0..<10 {
            if let at = manager.location { return Spot(lat: at.coordinate.latitude, lon: at.coordinate.longitude) }
            try? await Task.sleep(nanoseconds: waitNs / 10)
        }
        return nil
    }
}
