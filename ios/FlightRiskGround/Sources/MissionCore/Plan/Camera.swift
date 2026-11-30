import Foundation

/// A camera pointing straight down, its long image axis across the track.
public struct NadirCamera: Equatable, Sendable {
    public let hfovDeg: Double
    public let widthPx: Int
    public let heightPx: Int

    public init(hfovDeg: Double, widthPx: Int, heightPx: Int) {
        self.hfovDeg = hfovDeg
        self.widthPx = widthPx
        self.heightPx = heightPx
    }

    /// Raspberry Pi Camera Module 3 with the standard lens: 66 degrees horizontal field of view across a 4608 x 2592
    /// px frame. The reference's default field camera (`fleet_scale.PI_CAMERA_MODULE_3`).
    public static let piCameraModule3 = NadirCamera(hfovDeg: 66.0, widthPx: 4608, heightPx: 2592)
}

/// A camera given as plain values, any of which may be missing.
public struct CameraValues: Equatable, Sendable {
    public var hfovDeg: Double?
    public var widthPx: Int?
    public var heightPx: Int?

    public init(hfovDeg: Double? = nil, widthPx: Int? = nil, heightPx: Int? = nil) {
        self.hfovDeg = hfovDeg
        self.widthPx = widthPx
        self.heightPx = heightPx
    }
}

/// Ground width a nadir camera sees across its horizontal field of view at `altM` metres:
/// `2 * alt * tan(HFOV / 2)` (`coverage.nadir_swath_m`).
public func nadirSwathM(_ camera: NadirCamera, altM: Double) -> Double {
    precondition(altM.isFinite && altM > 0, "altM must be a positive number, got \(altM)")
    return 2 * altM * tan(radians(camera.hfovDeg) / 2)
}

@inline(__always) func radians(_ degrees: Double) -> Double { degrees / 180.0 * Double.pi }
@inline(__always) func degrees(_ radians: Double) -> Double { radians * 180.0 / Double.pi }

/// The camera of a `CameraValues`, or nil when no value is given (`fleet_scale._camera`). All three values are needed;
/// the field of view must be above 0 and below 180 degrees and the frame sides positive.
func cameraOf(_ values: CameraValues?) throws -> NadirCamera? {
    guard let values else { return nil }
    let named: [(String, Bool)] = [
        ("hfov_deg", values.hfovDeg != nil),
        ("width_px", values.widthPx != nil),
        ("height_px", values.heightPx != nil),
    ]
    let given = named.filter { $0.1 }
    if given.isEmpty { return nil }
    if given.count < named.count {
        let missing = named.filter { !$0.1 }.map { $0.0 }.sorted().joined(separator: ", ")
        throw refusal("camera_values_missing", subject: missing)
    }
    let hfov = values.hfovDeg!
    if !(hfov.isFinite && hfov > 0) { throw refusal("camera_hfov_invalid", hfov, subject: "hfov_deg") }
    if hfov >= 180.0 { throw refusal("camera_hfov_invalid", hfov, subject: "hfov_deg") }
    for (name, value) in [("width_px", values.widthPx!), ("height_px", values.heightPx!)] where value <= 0 {
        throw refusal("camera_pixels_invalid", Double(value), subject: name)
    }
    return NadirCamera(hfovDeg: hfov, widthPx: values.widthPx!, heightPx: values.heightPx!)
}
