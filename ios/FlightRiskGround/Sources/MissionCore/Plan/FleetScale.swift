import Foundation

/// A search area in metres: across the track (`widthM`) and along it (`depthM`).
public struct AreaM: Equatable, Sendable {
    public let widthM: Double
    public let depthM: Double

    public init(widthM: Double, depthM: Double) {
        self.widthM = widthM
        self.depthM = depthM
    }
}

/// One stretch of the area's width no lane sees, in metres from the near-left corner.
public struct UncoveredM: Equatable, Sendable {
    public let fromM: Double
    public let toM: Double

    public init(fromM: Double, toM: Double) {
        self.fromM = fromM
        self.toM = toM
    }
}

/// What one zone's drone must fly with (`FleetScale.edge_settings`), in metres.
public struct EdgeSetting: Equatable, Sendable {
    public let altSlotM: Double
    public let geofenceM: Double
    public let zoneXM: Double
}

/// The coordinator parameters of one plan scale, in centimetres (port of `fleet_scale.FleetScale`).
///
/// `environment` is the reference's `profile` (`room` or `field`). Field scales also carry where each drone takes off
/// across the track (`takeoffXCm`, from the search area's near-left corner), the camera's swath at the lowest slot,
/// the share of the width the lanes see, the reference's English coverage note and the uncovered stretches the note
/// names, so a screen can word them itself.
public struct FleetScale: Equatable, Sendable {
    public let environment: String
    public let widthCm: Int
    public let depthCm: Int
    public let stripCm: Int
    public let altSlotsCm: [Int]
    public let geofenceCm: Double
    public let zoneGapCm: Int
    public let takeoffXCm: [Double]?
    public let swathCm: Double?
    public let coverageFraction: Double?
    public let coverageNote: String
    public let uncoveredM: [UncoveredM]

    public init(
        environment: String, widthCm: Int, depthCm: Int, stripCm: Int, altSlotsCm: [Int], geofenceCm: Double,
        zoneGapCm: Int, takeoffXCm: [Double]? = nil, swathCm: Double? = nil, coverageFraction: Double? = nil,
        coverageNote: String = "", uncoveredM: [UncoveredM] = []
    ) {
        self.environment = environment
        self.widthCm = widthCm
        self.depthCm = depthCm
        self.stripCm = stripCm
        self.altSlotsCm = altSlotsCm
        self.geofenceCm = geofenceCm
        self.zoneGapCm = zoneGapCm
        self.takeoffXCm = takeoffXCm
        self.swathCm = swathCm
        self.coverageFraction = coverageFraction
        self.coverageNote = coverageNote
        self.uncoveredM = uncoveredM
    }

    /// Width of each drone's zone, as the coordinator computes it.
    public func zoneWidthCm(_ nDrones: Int) -> Int { floorDiv(widthCm - zoneGapCm * (nDrones - 1), nDrones) }

    /// What each zone's drone flies with, in zone order.
    public func edgeSettings(_ nDrones: Int) -> [EdgeSetting] {
        (0..<nDrones).map { i in
            let zoneXCm = takeoffXCm?[i] ?? Double(i * (zoneWidthCm(nDrones) + zoneGapCm))
            return EdgeSetting(
                altSlotM: Double(altSlotsCm[i % altSlotsCm.count]) / 100.0,
                geofenceM: geofenceCm / 100.0,
                zoneXM: zoneXCm / 100.0
            )
        }
    }
}

/// Optional field-scale inputs of `scaleFor`; a nil value takes the phone's default.
public struct FieldOptions: Equatable, Sendable {
    public var areaM: AreaM?
    public var altSlotsM: [Double]?
    public var overlap: Double?
    public var zoneGapM: Double?
    public var geofenceM: Double?

    public init(areaM: AreaM? = nil, altSlotsM: [Double]? = nil, overlap: Double? = nil, zoneGapM: Double? = nil, geofenceM: Double? = nil) {
        self.areaM = areaM
        self.altSlotsM = altSlotsM
        self.overlap = overlap
        self.zoneGapM = zoneGapM
        self.geofenceM = geofenceM
    }

    /// The reference's names of the options given, sorted.
    public func givenNames() -> [String] {
        var names: [String] = []
        if areaM != nil { names.append("area_m") }
        if altSlotsM != nil { names.append("alt_slots_m") }
        if overlap != nil { names.append("overlap") }
        if zoneGapM != nil { names.append("zone_gap_m") }
        if geofenceM != nil { names.append("geofence_m") }
        return names.sorted()
    }
}

/// Plan-scale constants of the reference module that have no registry row.
public enum ScaleLimits {
    /// Phase 1 plans areas up to this side length, in metres (`fleet_scale.MAX_FIELD_AREA_SIDE_M`).
    public static let maxFieldAreaSideM = 500.0
    /// Uncovered stretches narrower than this are lane rounding, not holes (`fleet_scale._MIN_HOLE_M`).
    static let minHoleM = 0.1
    /// Span comparisons in the coverage sweep allow this much floating-point noise (`fleet_scale._coverage`).
    static let sweepEpsilonM = 1e-6
}

/// The indoor plan (`fleet_scale.ROOM_SCALE`): the `tello` column of the registry's plan rows.
public let roomScale: FleetScale = {
    let tello = PhoneParams.profileTello
    let area = PlanParams.nums("plan.area_cm", tello)
    return FleetScale(
        environment: Environments.room,
        widthCm: Int(area[0]),
        depthCm: Int(area[1]),
        stripCm: Int(PlanParams.num("plan.strip_cm", tello)),
        altSlotsCm: PlanParams.nums("plan.alt_slots_cm", tello).map { Int($0) },
        geofenceCm: PlanParams.num("envelope.geofence_cm", tello),
        zoneGapCm: Int(PlanParams.num("plan.zone_gap_cm", tello))
    )
}()

/// The phone's field altitude slots for `nDrones` drones, in centimetres (plan section 2.3): the registry's
/// `plan.alt_slots_cm` extended upward by `plan.min_slot_separation_cm`. With `lowestCm` (the one "Height" the user
/// sets) the slots shift so the lowest is that height; the others keep their spacing.
public func fieldSlotsCm(_ nDrones: Int, lowestCm: Int? = nil) -> [Int] {
    precondition(nDrones >= 1, "nDrones must be at least 1, got \(nDrones)")
    let generic = PhoneParams.profileGeneric
    let separation = Int(PlanParams.num("plan.min_slot_separation_cm", generic))
    var slots = Array(PlanParams.nums("plan.alt_slots_cm", generic).map { Int($0) }.prefix(nDrones))
    while slots.count < nDrones { slots.append(slots[slots.count - 1] + separation) }
    let shift = lowestCm.map { $0 - slots[0] } ?? 0
    return slots.map { $0 + shift }
}

private func positive(_ id: String, _ value: Double, subject: String? = nil) throws -> Double {
    if !(value.isFinite && value > 0) { throw refusal(id, value, subject: subject) }
    return value
}

/// An outdoor plan for `nDrones` GPS drones (port of `fleet_scale.field_scale`).
///
/// The area is split into one zone per drone across its width. In each zone the lanes are inset by half the nadir
/// swath at the lowest slot and spaced at most `swath * (1 - overlap)` apart, rounding the lane count up. Each drone
/// takes off half a swath inside its zone. The geofence, unless given, is the farthest lane point plus
/// `plan.field_fence_margin_cm`. Every refusal of the reference is a `PlanRefusal` with the same id.
///
/// A nil `altSlotsM`, `overlap` or `zoneGapM` takes the registry default (`generic_multirotor` column).
public func fieldScale(
    nDrones: Int,
    areaM: AreaM,
    altSlotsM: [Double]? = nil,
    camera: NadirCamera = .piCameraModule3,
    overlap: Double? = nil,
    zoneGapM: Double? = nil,
    geofenceM: Double? = nil
) throws -> FleetScale {
    let generic = PhoneParams.profileGeneric
    let altSlotsM = altSlotsM ?? fieldSlotsCm(max(nDrones, 1)).map { Double($0) / 100.0 }
    let overlap = overlap ?? PlanParams.num("search.required_overlap_pct", generic) / 100.0
    let zoneGapM = zoneGapM ?? PlanParams.num("plan.zone_gap_cm", generic) / 100.0
    if nDrones < 1 { throw refusal("drones_not_positive", Double(nDrones)) }
    let widthM = try positive("area_not_positive", areaM.widthM, subject: "width")
    let depthM = try positive("area_not_positive", areaM.depthM, subject: "depth")
    if max(widthM, depthM) > ScaleLimits.maxFieldAreaSideM {
        throw refusal("area_side_too_large", ScaleLimits.maxFieldAreaSideM, widthM, depthM)
    }
    if !(overlap >= 0 && overlap < 1) { throw refusal("overlap_out_of_range", 0, 1, overlap) }
    let gapM = zoneGapM
    if !gapM.isFinite || gapM < 0 { throw refusal("zone_gap_invalid", 0, zoneGapM) }
    let given = try altSlotsM.map { try positive("slot_not_positive", $0) }
    if given.isEmpty { throw refusal("slots_missing") }
    if given.count < nDrones { throw refusal("slots_fewer_than_drones", Double(nDrones), Double(nDrones), Double(given.count)) }
    let slots = Array(given.prefix(nDrones))
    let slotBound = PlanParams.bound("envelope.alt_slot_cm", generic)
    for slot in slots where !(slotBound.lo <= slot * 100 && slot * 100 <= slotBound.hi) {
        throw PlanRefusal(id: "slot_out_of_range", values: [slot, slotBound.lo / 100, slotBound.hi / 100])
    }
    let separationM = PlanParams.num("plan.min_slot_separation_cm", generic) / 100.0
    let ordered = slots.sorted()
    for i in 1..<max(ordered.count, 1) where ordered[i] - ordered[i - 1] < separationM {
        throw PlanRefusal(id: "slots_too_close", values: [separationM] + slots)
    }
    let swathM = nadirSwathM(camera, altM: ordered[0])
    let halfM = swathM / 2
    let spacingM = swathM * (1 - overlap)
    // The narrowest lane spacing a field plan accepts is the registry's lower bound of plan.strip_cm (2 m).
    let minStripM = PlanParams.bound("plan.strip_cm", generic).lo / 100
    if spacingM < minStripM { throw refusal("lane_spacing_too_small", spacingM, minStripM) }
    let zoneWM = (widthM - gapM * Double(nDrones - 1)) / Double(nDrones)
    if zoneWM < Double(PlanParams.moveMinCm(generic)) / 100.0 { throw refusal("area_too_narrow", widthM, Double(nDrones), gapM) }
    let innerM = zoneWM - 2 * halfM
    let lanes: Int
    let stripCm: Int
    let insetM: Double
    let zoneCCm: Int
    if innerM <= 0 {
        // One centre lane sees the whole zone.
        lanes = 1
        stripCm = Int((spacingM * 100).rounded(.down))
        insetM = zoneWM / 2
        zoneCCm = stripCm
    } else {
        lanes = Int((innerM / spacingM).rounded(.up)) + 1
        stripCm = Int((innerM / Double(lanes - 1) * 100).rounded(.down))
        insetM = halfM
        // The coordinator then lays exactly this many lanes.
        zoneCCm = lanes * stripCm
    }
    let pitchCm = roundHalfEven((zoneWM + gapM) * 100)
    let gapCCm = pitchCm - zoneCCm
    let takeoffX = (0..<nDrones).map { Double($0 * pitchCm) + insetM * 100 }
    let spanXM = Double((lanes - 1) * stripCm) / 100.0
    let neededM = max(spanXM, depthM) + PlanParams.num("plan.field_fence_margin_cm", generic) / 100.0
    let fenceM = try geofenceM.map { try positive("geofence_not_positive", $0) } ?? neededM
    if fenceM < max(spanXM, depthM) { throw refusal("geofence_smaller_than_lanes", fenceM, spanXM, depthM) }
    let maxFenceCm = PlanParams.num("envelope.max_geofence_cm", generic)
    if fenceM * 100 > maxFenceCm { throw refusal("geofence_above_limit", fenceM, maxFenceCm / 100) }
    let cov = coverage(widthM: widthM, takeoffXCm: takeoffX, lanes: lanes, stripM: Double(stripCm) / 100.0, halfM: halfM)
    return FleetScale(
        environment: Environments.field,
        widthCm: nDrones * zoneCCm + (nDrones - 1) * gapCCm,
        depthCm: roundHalfEven(depthM * 100),
        stripCm: stripCm,
        altSlotsCm: slots.map { roundHalfEven($0 * 100) },
        geofenceCm: (fenceM * 100).rounded(.up),
        zoneGapCm: gapCCm,
        takeoffXCm: takeoffX,
        swathCm: swathM * 100,
        coverageFraction: cov.fraction,
        coverageNote: cov.note,
        uncoveredM: cov.holes
    )
}

/// The plan scale of one environment for `nDrones` drones (port of `fleet_scale.scale_for`).
///
/// `room` gives `roomScale` whatever camera is given and refuses any field option. `field` gives `fieldScale` with the
/// camera given (or the Pi Camera Module 3) and the options given (or the registry defaults); a field plan needs an
/// area (`area_missing`). The camera values are validated for either environment.
public func scaleFor(_ environment: String, nDrones: Int, camera: CameraValues? = nil, options: FieldOptions = FieldOptions()) throws -> FleetScale {
    if environment != Environments.room && environment != Environments.field {
        throw refusal("environment_unknown", subject: environment)
    }
    if nDrones <= 0 { throw refusal("drones_not_positive", Double(nDrones)) }
    let model = try cameraOf(camera)
    if environment == Environments.room {
        let given = options.givenNames()
        if !given.isEmpty { throw refusal("room_takes_no_options", subject: given.joined(separator: ", ")) }
        return roomScale
    }
    guard let area = options.areaM else { throw refusal("area_missing") }
    return try fieldScale(
        nDrones: nDrones,
        areaM: area,
        altSlotsM: options.altSlotsM ?? fieldSlotsCm(nDrones).map { Double($0) / 100.0 },
        camera: model ?? .piCameraModule3,
        overlap: options.overlap,
        zoneGapM: options.zoneGapM,
        geofenceM: options.geofenceM
    )
}

struct Coverage {
    let fraction: Double
    let note: String
    let holes: [UncoveredM]
}

/// Python's `format(x, ".<n>f")`: half to even on the exact binary value.
func fixed(_ x: Double, _ decimals: Int) -> String { String(format: "%.\(decimals)f", x) }

/// Share of the area's width the lanes see at the lowest slot, and the stretches not seen (`fleet_scale._coverage`).
func coverage(widthM: Double, takeoffXCm: [Double], lanes: Int, stripM: Double, halfM: Double) -> Coverage {
    var spans: [(Double, Double)] = []
    for x in takeoffXCm {
        for k in 0..<lanes {
            spans.append((max(0.0, x / 100 + Double(k) * stripM - halfM), min(widthM, x / 100 + Double(k) * stripM + halfM)))
        }
    }
    spans.sort { $0.0 != $1.0 ? $0.0 < $1.0 : $0.1 < $1.1 }
    var covered = 0.0
    var edge = 0.0
    var holes: [UncoveredM] = []
    for (lo, hi) in spans {
        if lo > edge + ScaleLimits.sweepEpsilonM { holes.append(UncoveredM(fromM: edge, toM: lo)) }
        if hi > edge {
            covered += hi - max(lo, edge)
            edge = hi
        }
    }
    if edge < widthM - ScaleLimits.sweepEpsilonM { holes.append(UncoveredM(fromM: edge, toM: widthM)) }
    let fraction = min(1.0, covered / widthM)
    let shown = holes.filter { $0.toM - $0.fromM >= ScaleLimits.minHoleM }
    if shown.isEmpty { return Coverage(fraction: fraction, note: "the lanes cover the whole area at the lowest slot", holes: shown) }
    let text = shown.map { "\(fixed($0.fromM, 1))-\(fixed($0.toM, 1)) m" }.joined(separator: ", ")
    return Coverage(
        fraction: fraction,
        note: "\(fixed(fraction * 100, 0))% of the width is covered; not seen: \(text) across from the near-left corner",
        holes: shown
    )
}
