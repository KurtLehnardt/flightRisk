import Foundation

/// Mean Earth radius in metres, as the reference uses it (`geo.EARTH_RADIUS_M`).
public let earthRadiusM = 6_371_008.8

/// Degrees times 10^7, rounded half up as Kotlin's `roundToLong` does.
public func toE7(_ degrees: Double) -> Int { Int((degrees * 1e7 + 0.5).rounded(.down)) }

/// A latitude and longitude in degrees.
public struct LatLon: Equatable, Sendable {
    public let lat: Double
    public let lon: Double

    public init(lat: Double, lon: Double) {
        self.lat = lat
        self.lon = lon
    }

    /// Degrees times 10^7, as MAVLink and the mission log carry coordinates.
    public var latE7: Int { toE7(lat) }
    public var lonE7: Int { toE7(lon) }
}

/// A plan-frame point in centimetres: `x` to the right of the heading, `y` forward along it.
public struct FramePoint: Equatable, Sendable {
    public let x: Double
    public let y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }
}

/// Python's float `%`: the result takes the sign of the divisor, and a zero result is +0.0.
func pythonMod(_ x: Double, _ m: Double) -> Double {
    let r = x.truncatingRemainder(dividingBy: m)
    if r == 0 { return 0.0 }
    return ((m < 0) != (r < 0)) ? r + m : r
}

/// Where the plan frame's origin is on the Earth and which way its forward axis points (port of `geo.PlanAnchor`).
///
/// `x` grows to the right of the heading and `y` forward along it. `headingDeg` is the compass bearing of the
/// forward axis, normalised to [0, 360). The latitude must be within -85 to 85 degrees and the longitude within -180
/// to 180; anything else, or a value that is not finite, is refused with `anchor_invalid`.
public struct PlanAnchor: Equatable, Sendable {
    /// The flat-earth frame is only used away from the poles.
    public static let maxLat = 85.0

    public let lat: Double
    public let lon: Double
    public let headingDeg: Double

    public init(lat: Double, lon: Double, headingDeg: Double = 0.0) throws {
        for (name, value) in [("lat", lat), ("lon", lon), ("heading_deg", headingDeg)] where !value.isFinite {
            throw refusal("anchor_invalid", value, subject: name)
        }
        if !(lat >= -Self.maxLat && lat <= Self.maxLat) {
            throw refusal("anchor_invalid", -Self.maxLat, Self.maxLat, lat, subject: "lat")
        }
        if !(lon >= -180.0 && lon <= 180.0) { throw refusal("anchor_invalid", -180.0, 180.0, lon, subject: "lon") }
        self.lat = lat
        self.lon = lon
        self.headingDeg = pythonMod(headingDeg, 360.0)
    }
}

/// The latitude and longitude of the plan-frame point (`xCm`, `yCm`) (`geo.frame_to_latlon`). The flat-earth offset is
/// accurate to well under a metre over a few kilometres.
public func frameToLatLon(_ anchor: PlanAnchor, xCm: Double, yCm: Double) -> LatLon {
    let h = radians(anchor.headingDeg)
    let eastM = (xCm * cos(h) + yCm * sin(h)) / 100.0
    let northM = (yCm * cos(h) - xCm * sin(h)) / 100.0
    let dLat = degrees(northM / earthRadiusM)
    let dLon = degrees(eastM / (earthRadiusM * cos(radians(anchor.lat))))
    return LatLon(lat: anchor.lat + dLat, lon: anchor.lon + dLon)
}

/// The plan-frame point at `lat`, `lon`; the exact inverse of `frameToLatLon` (`geo.latlon_to_frame`).
public func latLonToFrame(_ anchor: PlanAnchor, lat: Double, lon: Double) -> FramePoint {
    let northM = radians(lat - anchor.lat) * earthRadiusM
    let eastM = radians(lon - anchor.lon) * earthRadiusM * cos(radians(anchor.lat))
    let h = radians(anchor.headingDeg)
    let xM = eastM * cos(h) - northM * sin(h)
    let yM = eastM * sin(h) + northM * cos(h)
    return FramePoint(x: xM * 100.0, y: yM * 100.0)
}
