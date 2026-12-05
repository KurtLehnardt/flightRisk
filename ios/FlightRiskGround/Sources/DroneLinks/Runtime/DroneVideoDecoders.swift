import Foundation

/// One H.264 decoder per drone, fed by the runner's `VideoSink`. Each drone decodes on its own serial queue, so a slow
/// drone never delays another and the decoder, which is not thread safe, is only touched from its queue.
/// `onFrame` is called from a VideoToolbox thread.
public final class DroneVideoDecoders: @unchecked Sendable {
    public typealias FrameHandler = @Sendable (_ droneId: String, _ frame: DecodedFrame) -> Void

    private struct Lane {
        let queue: DispatchQueue
        let decoder: H264Decoder
    }

    private let lock = NSLock()
    private var lanes: [String: Lane] = [:]
    private let onFrame: FrameHandler

    public init(onFrame: @escaping FrameHandler) {
        self.onFrame = onFrame
    }

    /// The runner's video sink: `MissionRunner(video: decoders.sink)`.
    public var sink: VideoSink {
        { [self] id, nal, _ in feed(id, nal) }
    }

    /// Feeds one NAL unit without a start code.
    public func feed(_ droneId: String, _ nal: Data) {
        let lane = self.lane(droneId)
        lane.queue.async {
            do {
                try lane.decoder.decode(nal: nal)
            } catch {
                // The decoder counts it; the next IDR picture recovers the picture.
            }
        }
    }

    /// Waits for every frame in flight of every drone.
    public func flush() {
        lock.lock(); let all = Array(lanes.values); lock.unlock()
        for lane in all { lane.queue.sync { lane.decoder.flush() } }
    }

    /// The frames decoded so far for a drone.
    public func framesDecoded(_ droneId: String) -> Int {
        lock.lock(); let lane = lanes[droneId]; lock.unlock()
        return lane?.queue.sync { lane?.decoder.framesDecoded ?? 0 } ?? 0
    }

    private func lane(_ id: String) -> Lane {
        lock.lock(); defer { lock.unlock() }
        if let lane = lanes[id] { return lane }
        let decoder = H264Decoder()
        decoder.onFrame = { [onFrame] frame in onFrame(id, frame) }
        let lane = Lane(queue: DispatchQueue(label: "drone-video-\(id)"), decoder: decoder)
        lanes[id] = lane
        return lane
    }
}
