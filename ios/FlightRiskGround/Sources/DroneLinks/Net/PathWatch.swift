import Foundation
import Network

/// A snapshot of the network paths that matter to a mission.
public struct PathSnapshot: Equatable, Sendable {
    /// True when a Wi-Fi interface is usable, which the drone link requires.
    public var wifiAvailable: Bool
    /// True when a cellular interface is usable, which uploads fall back to.
    public var cellularAvailable: Bool
    /// True when the default path can reach the internet.
    public var defaultPathHasInternet: Bool

    public init(wifiAvailable: Bool, cellularAvailable: Bool, defaultPathHasInternet: Bool) {
        self.wifiAvailable = wifiAvailable
        self.cellularAvailable = cellularAvailable
        self.defaultPathHasInternet = defaultPathHasInternet
    }
}

/// Reports path changes. Tests supply a fake; the app uses `SystemPathWatch`.
public protocol PathWatch: AnyObject {
    /// The latest known snapshot.
    var current: PathSnapshot { get }
    /// Starts watching. The handler is called on each change, on an unspecified queue.
    func start(_ handler: @escaping @Sendable (PathSnapshot) -> Void)
    func stop()
}

/// `PathWatch` over `NWPathMonitor`.
public final class SystemPathWatch: PathWatch, @unchecked Sendable {
    private let lock = NSLock()
    private var monitor: NWPathMonitor?
    private var snapshot = PathSnapshot(wifiAvailable: false, cellularAvailable: false, defaultPathHasInternet: false)
    private let queue = DispatchQueue(label: "flightrisk.pathwatch")

    public init() {}

    public var current: PathSnapshot {
        lock.lock(); defer { lock.unlock() }
        return snapshot
    }

    public static func snapshot(of path: NWPath) -> PathSnapshot {
        PathSnapshot(
            wifiAvailable: path.availableInterfaces.contains { $0.type == .wifi },
            cellularAvailable: path.availableInterfaces.contains { $0.type == .cellular },
            defaultPathHasInternet: path.status == .satisfied
        )
    }

    public func start(_ handler: @escaping @Sendable (PathSnapshot) -> Void) {
        stop()
        let m = NWPathMonitor()
        m.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let s = Self.snapshot(of: path)
            self.lock.lock(); self.snapshot = s; self.lock.unlock()
            handler(s)
        }
        lock.lock(); monitor = m; lock.unlock()
        m.start(queue: queue)
    }

    public func stop() {
        lock.lock()
        let m = monitor
        monitor = nil
        lock.unlock()
        m?.cancel()
    }
}
