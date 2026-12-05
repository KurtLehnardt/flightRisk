import Foundation
import Network

/// One UDP channel of the Tello link on Network.framework: either a connection to the drone's host and port
/// (the command channel, whose replies come back on the same flow) or a listener on a local port (the state and
/// video streams, which the drone pushes to the phone).
///
/// Every channel takes its `NWParameters` from the caller, which is `DroneNetwork.udpParameters()` on a phone
/// (Wi-Fi required, cellular prohibited). Tests on the loopback interface pass plain UDP parameters.
final class TelloUdpChannel: @unchecked Sendable {
    private enum Mode {
        case connect(NWEndpoint.Host, NWEndpoint.Port)
        case listen
    }

    private let mode: Mode
    private let parameters: NWParameters
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var handler: ((Data, String?) -> Void)?
    private var closed = false
    private var connection: NWConnection?
    private var accepted: [NWConnection] = []
    private var listener: NWListener?
    private var boundPort = 0

    private init(mode: Mode, parameters: NWParameters, label: String) {
        self.mode = mode
        self.parameters = parameters
        self.queue = DispatchQueue(label: label)
    }

    /// A channel that sends to `host`:`port` and receives that peer's replies.
    static func connect(host: String, port: Int, parameters: NWParameters, label: String) -> TelloUdpChannel? {
        guard port > 0, port <= 65535, let p = NWEndpoint.Port(rawValue: UInt16(port)) else { return nil }
        return TelloUdpChannel(mode: .connect(NWEndpoint.Host(host), p), parameters: parameters, label: label)
    }

    /// A channel that listens on `port` (0 for any free port). Returns nil when the port cannot be bound.
    static func listen(port: Int, parameters: NWParameters, label: String) -> TelloUdpChannel? {
        guard port >= 0, port <= 65535 else { return nil }
        let channel = TelloUdpChannel(mode: .listen, parameters: parameters, label: label)
        return channel.bind(port: port) ? channel : nil
    }

    /// The local port a listening channel is bound to (the real one when bound with port 0).
    var localPort: Int { boundPort }

    private func bind(port: Int) -> Bool {
        let listener: NWListener
        do {
            if port == 0 {
                listener = try NWListener(using: parameters)
            } else {
                listener = try NWListener(using: parameters, on: NWEndpoint.Port(rawValue: UInt16(port))!)
            }
        } catch {
            return false
        }
        let ready = DispatchSemaphore(value: 0)
        let flags = Flags()
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready:
                flags.ok = true
                if !flags.signalled { flags.signalled = true; ready.signal() }
            case .failed, .cancelled:
                if !flags.signalled { flags.signalled = true; ready.signal() }
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        listener.start(queue: queue)
        if ready.wait(timeout: .now() + 3) == .timedOut || !flags.ok {
            listener.cancel()
            return false
        }
        boundPort = Int(listener.port?.rawValue ?? UInt16(port))
        self.listener = listener
        return true
    }

    private final class Flags: @unchecked Sendable {
        var ok = false
        var signalled = false
    }

    /// Starts receiving. `handler` gets each datagram and its source address (nil when unknown), on the channel's
    /// own queue. Call it once.
    func start(onReceive handler: @escaping (Data, String?) -> Void) {
        lock.lock()
        self.handler = handler
        let isClosed = closed
        lock.unlock()
        if isClosed { return }
        if case let .connect(host, port) = mode {
            let connection = NWConnection(host: host, port: port, using: parameters)
            lock.lock()
            self.connection = connection
            lock.unlock()
            connection.start(queue: queue)
            receiveLoop(connection, source: Self.address(of: host))
        }
    }

    private func accept(_ connection: NWConnection) {
        lock.lock()
        if closed {
            lock.unlock()
            connection.cancel()
            return
        }
        accepted.append(connection)
        lock.unlock()
        var source: String?
        if case let .hostPort(host, _) = connection.endpoint { source = Self.address(of: host) }
        connection.start(queue: queue)
        receiveLoop(connection, source: source)
    }

    private func receiveLoop(_ connection: NWConnection, source: String?) {
        connection.receiveMessage { [weak self, weak connection] data, _, _, error in
            guard let self, let connection else { return }
            if let data, !data.isEmpty {
                self.lock.lock()
                let h = self.handler
                let isClosed = self.closed
                self.lock.unlock()
                if !isClosed { h?(data, source) }
            }
            if error != nil { return }
            self.lock.lock()
            let isClosed = self.closed
            self.lock.unlock()
            if !isClosed { self.receiveLoop(connection, source: source) }
        }
    }

    /// Sends one datagram. Returns false when the channel is closed or never connected.
    @discardableResult
    func send(_ data: Data) -> Bool {
        lock.lock()
        let connection = closed ? nil : self.connection
        lock.unlock()
        guard let connection else { return false }
        connection.send(content: data, completion: .contentProcessed { _ in })
        return true
    }

    func close() {
        lock.lock()
        if closed {
            lock.unlock()
            return
        }
        closed = true
        let all = accepted + (connection.map { [$0] } ?? [])
        accepted = []
        connection = nil
        let l = listener
        listener = nil
        lock.unlock()
        for c in all { c.cancel() }
        l?.cancel()
    }

    /// An address without its zone, and without the IPv4-mapped IPv6 prefix, so sources compare equal to the
    /// configured host string.
    static func address(of host: NWEndpoint.Host) -> String {
        normalize("\(host)")
    }

    static func normalize(_ text: String) -> String {
        var s = text
        if let percent = s.firstIndex(of: "%") { s = String(s[..<percent]) }
        if s.lowercased().hasPrefix("::ffff:") { s = String(s.dropFirst(7)) }
        return s
    }
}
