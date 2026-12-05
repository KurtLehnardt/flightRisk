import Foundation
import MissionCore

/// Milliseconds on a monotonic clock. Tests inject their own.
public protocol MavClock: Sendable {
    func nowMs() -> Int64
}

public struct SystemMavClock: MavClock {
    public init() {}
    public func nowMs() -> Int64 { Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000) }
}

/// The MAVLink client of one drone: `MavlinkEngine` driven by a `MavTransport` and a clock. The operations
/// suspend until the vehicle answers or the tries run out. An operation keeps running when its caller is
/// cancelled, so a Land that was sent is not abandoned half way.
///
/// Every engine call runs on one serial queue. Call `close()` when done; it stops the heartbeats, so the
/// vehicle's GCS failsafe takes over.
public final class MavlinkClient: @unchecked Sendable {
    private static let idleWaitMs: Int64 = 100
    public static let defaultConnectTimeoutMs: Int64 = 10_000

    private let queue = DispatchQueue(label: "mavlink-client")
    private let transport: MavTransport
    private let clock: MavClock
    private let engine: MavlinkEngine
    private let stream: Bool
    private var parser = MAVLinkParser()
    private var closed = false
    private var tick: DispatchWorkItem?

    public init(
        droneId: String,
        transport: MavTransport,
        clock: MavClock = SystemMavClock(),
        config: MavConfig = MavConfig(),
        linkListener: ((Bool) -> Void)? = nil
    ) {
        self.transport = transport
        self.clock = clock
        self.stream = transport.isStream
        self.engine = MavlinkEngine(
            droneId: droneId,
            listenMode: transport.isListening,
            transmit: { [weak transport] frame in _ = transport?.send(frame) },
            config: config,
            linkListener: linkListener
        )
        transport.start { [weak self] bytes in
            self?.queue.async { self?.received(bytes) }
        }
        queue.async { self.schedule() }
    }

    private func received(_ bytes: Data) {
        if closed { return }
        let frames = stream ? parser.feed(bytes) : MAVLinkCodec.decodeAll(bytes)
        if frames.isEmpty { return }
        let now = clock.nowMs()
        for frame in frames { engine.onFrame(frame, now: now) }
        schedule()
    }

    /// Runs what is due and arms the next tick. Must run on the queue.
    private func schedule() {
        if closed { return }
        tick?.cancel()
        let now = clock.nowMs()
        engine.advance(now: now)
        let wait: Int64
        if let next = engine.nextDeadline() {
            wait = min(max(next - now, 1), Self.idleWaitMs)
        } else {
            wait = Self.idleWaitMs
        }
        let item = DispatchWorkItem { [weak self] in self?.schedule() }
        tick = item
        queue.asyncAfter(deadline: .now() + .milliseconds(Int(wait)), execute: item)
    }

    private func run<T>(_ start: @escaping (Int64) -> MavOp<T>) async -> MavOutcome<T> {
        await withCheckedContinuation { (cont: CheckedContinuation<MavOutcome<T>, Never>) in
            queue.async {
                if self.closed {
                    cont.resume(returning: .refused("closed"))
                    return
                }
                let op = start(self.clock.nowMs())
                op.onComplete { cont.resume(returning: $0) }
                self.schedule()
            }
        }
    }

    /// Waits for the vehicle's autopilot heartbeat; times out after `timeoutMs`.
    public func connect(timeoutMs: Int64 = MavlinkClient.defaultConnectTimeoutMs) async -> MavOutcome<ConnectInfo> {
        await run { self.engine.connect(now: $0, timeoutMs: timeoutMs) }
    }

    public func requestStreams() async -> MavOutcome<StreamsResult> { await run { self.engine.requestStreams(now: $0) } }

    public func requestHome() async -> MavOutcome<HomePosition> { await run { self.engine.requestHome(now: $0) } }

    public func readVersion() async -> MavOutcome<AutopilotVersionInfo> { await run { self.engine.readVersion(now: $0) } }

    public func readParam(_ names: String...) async -> MavOutcome<ParamReading> {
        await run { self.engine.readParam(names, now: $0) }
    }

    public func uploadMission(_ items: [MavMissionItem], home: HomePoint?) async -> MavOutcome<Void> {
        await run { self.engine.uploadMission(items, home: home, now: $0) }
    }

    /// Hold mode, arm, MISSION_START: the uploaded mission takes off.
    public func start() async -> MavOutcome<Void> { await run { self.engine.start(now: $0) } }

    public func hold() async -> MavOutcome<Void> { await run { self.engine.hold(now: $0) } }

    public func resume() async -> MavOutcome<Void> { await run { self.engine.resume(now: $0) } }

    public func returnHome() async -> MavOutcome<Void> { await run { self.engine.returnHome(now: $0) } }

    public func land() async -> MavOutcome<Void> { await run { self.engine.land(now: $0) } }

    /// The raw telemetry now. Do not call it from inside an operation callback.
    public func snapshot() -> MavSnapshot {
        queue.sync { engine.snapshot(now: clock.nowMs()) }
    }

    /// The status texts received so far.
    public func statusTexts() -> [StatusText] {
        queue.sync { engine.statusTexts }
    }

    public func close() {
        queue.sync {
            if closed { return }
            closed = true
            engine.stopHeartbeats()
            tick?.cancel()
        }
        transport.close()
    }
}
