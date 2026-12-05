import CoreGraphics
import DroneLinks
import Foundation
import VideoToolbox

/// The video of every drone the phone flies. `sink` is the runner's `VideoSink`: each NAL unit goes to that drone's
/// decoder (`DroneVideoDecoders`), and each decoded picture becomes the drone's newest frame. A search uses only
/// these frames, never the phone camera.
final class MissionFrames: @unchecked Sendable {
    /// A drone's video counts as live while its newest picture is this young (the runner's rule).
    static let liveMs: Int64 = MissionRunner.liveVideoMs

    private struct Stamped {
        let image: CGImage
        let arrivedAtMs: Int64
    }

    private let lock = NSLock()
    private var latest: [String: Stamped] = [:]
    private var newest: (id: String, frame: Stamped)?
    private var lastArrivalMs: Int64 = 0
    private var served: String?
    private var closed = false
    private let clockMs: @Sendable () -> Int64
    private let maxAgeMs: Int64
    private var decoders: DroneVideoDecoders?

    init(maxAgeMs: Int64 = MissionFrames.liveMs, clockMs: @escaping @Sendable () -> Int64 = {
        Int64(Date().timeIntervalSince1970 * 1000)
    }) {
        self.clockMs = clockMs
        self.maxAgeMs = maxAgeMs
        decoders = DroneVideoDecoders { [weak self] id, frame in
            guard let image = Self.image(of: frame) else { return }
            self?.ingest(id: id, image: image)
        }
    }

    /// The runner's video sink: `MissionRunner(video: frames.sink)`.
    var sink: VideoSink {
        guard let decoders else { return { _, _, _ in } }
        return decoders.sink
    }

    private static func image(of frame: DecodedFrame) -> CGImage? {
        var out: CGImage?
        VTCreateCGImageFromCVPixelBuffer(frame.pixelBuffer, options: nil, imageOut: &out)
        return out
    }

    /// Takes one decoded picture of drone `id`. Arrival times grow by at least one millisecond, so the frame source
    /// never mistakes two pictures for one.
    func ingest(id: String, image: CGImage) {
        lock.lock(); defer { lock.unlock() }
        if closed { return }
        let at = max(clockMs(), lastArrivalMs + 1)
        lastArrivalMs = at
        let stamped = Stamped(image: image, arrivedAtMs: at)
        latest[id] = stamped
        newest = (id, stamped)
    }

    /// The newest picture of drone `id`, for its video tile.
    func image(_ id: String) -> CGImage? {
        lock.lock(); defer { lock.unlock() }
        return latest[id]?.image
    }

    /// The drones whose newest picture is younger than the age limit.
    func liveDrones() -> Set<String> {
        lock.lock(); defer { lock.unlock() }
        let now = clockMs()
        return Set(latest.filter { now - $0.value.arrivedAtMs <= maxAgeMs }.keys)
    }

    /// The newest picture of any drone, with its arrival time, or nil when none is fresh. Remembers which drone made it.
    func newestFrame() -> (image: CGImage, arrivedAtMs: Int64)? {
        lock.lock(); defer { lock.unlock() }
        guard let newest, clockMs() - newest.frame.arrivedAtMs <= maxAgeMs else { return nil }
        served = newest.id
        return (newest.frame.image, newest.frame.arrivedAtMs)
    }

    /// The drone that made the picture `newestFrame` handed out last, or nil before any.
    var lastSourceId: String? {
        lock.lock(); defer { lock.unlock() }
        return served
    }

    /// Forgets every picture and stops taking new ones.
    func close() {
        lock.lock()
        closed = true
        latest = [:]
        newest = nil
        let all = decoders
        decoders = nil
        lock.unlock()
        all?.flush()
    }
}

/// The search pipeline's view of the mission: it is "connected" while any drone has live video, and it serves the
/// newest picture across drones. `DroneFrameSource` serves each picture once and drops pictures older than 2 s.
@MainActor
final class DirectDroneLink: DroneLink {
    private let frames: MissionFrames

    init(frames: MissionFrames) {
        self.frames = frames
    }

    var hasConnectedDrone: Bool { !frames.liveDrones().isEmpty }

    func newestFrame() -> DroneFrame? {
        guard let frame = frames.newestFrame() else { return nil }
        return DroneFrame(image: frame.image, arrivedAt: Date(timeIntervalSince1970: Double(frame.arrivedAtMs) / 1000))
    }
}
