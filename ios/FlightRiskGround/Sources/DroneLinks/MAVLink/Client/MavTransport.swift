import Foundation
import Network

/// A link to one vehicle. The client sends whole frames and receives bytes: one datagram per chunk on a
/// datagram transport, any chunk of the byte stream on a stream transport (`isStream`).
public protocol MavTransport: AnyObject {
    /// True when the transport learns the vehicle's address from its first packet, so the phone cannot speak first.
    var isListening: Bool { get }

    /// True for a byte stream (TCP), where frames may be split across chunks.
    var isStream: Bool { get }

    /// Sends one frame. Returns false when it could not be sent (no address yet, or the transport is closed).
    func send(_ frame: Data) -> Bool

    /// Starts receiving. `handler` is called for each chunk of received bytes, on the transport's own queue.
    /// Call it once, before the first operation.
    func start(onReceive handler: @escaping (Data) -> Void)

    func close()
}

/// MAVLink over UDP on Network.framework. Host mode sends to the given address and accepts packets from that
/// address only. Listen mode binds the port and sends to the source of the latest MAVLink packet.
///
/// Every connection takes its `NWParameters` from `DroneNetwork.udpParameters()` unless the caller passes its
/// own, so on a phone the traffic stays on the drone's Wi-Fi and never falls back to cellular. Tests on the
/// loopback interface pass plain UDP parameters.
public final class UdpMavTransport: MavTransport, @unchecked Sendable {
    /// The parameters production code uses: Wi-Fi required, cellular prohibited.
    public static func defaultParameters() -> NWParameters { DroneNetwork.udpParameters() }

    private enum Mode {
        case host(NWEndpoint.Host, NWEndpoint.Port)
        case listen
    }

    private let mode: Mode
    private let parameters: NWParameters
    private let queue = DispatchQueue(label: "mavlink-udp")
    private let lock = NSLock()
    private var handler: ((Data) -> Void)?
    private var closed = false
    private var current: NWConnection?
    private var connections: [NWConnection] = []
    private var listener: NWListener?
    private var boundPort: UInt16 = 0

    private init(mode: Mode, parameters: NWParameters) {
        self.mode = mode
        self.parameters = parameters
    }

    /// Host mode: sends to `host`:`port` first.
    public static func host(_ host: String, port: Int, parameters: NWParameters = UdpMavTransport.defaultParameters()) -> UdpMavTransport? {
        guard let p = NWEndpoint.Port(rawValue: UInt16(clamping: port)), port > 0 else { return nil }
        return UdpMavTransport(mode: .host(NWEndpoint.Host(host), p), parameters: parameters)
    }

    /// Listen mode: binds `port` (0 for any free port) and replies to the source of the latest packet.
    /// Returns nil when the port cannot be bound.
    public static func listen(port: Int, parameters: NWParameters = UdpMavTransport.defaultParameters()) -> UdpMavTransport? {
        let t = UdpMavTransport(mode: .listen, parameters: parameters)
        return t.bind(port: port) ? t : nil
    }

    /// Opens the UDP transport for `address`; a TCP address is not a UDP transport.
    public static func open(_ address: MavAddress, parameters: NWParameters = UdpMavTransport.defaultParameters()) -> UdpMavTransport? {
        switch address {
        case let .host(host, port): return Self.host(host, port: port, parameters: parameters)
        case let .listen(port): return Self.listen(port: port, parameters: parameters)
        case .tcpOut: return nil
        }
    }

    public var isListening: Bool {
        if case .listen = mode { return true }
        return false
    }

    public var isStream: Bool { false }

    /// The local port of a listening transport (the real one when bound with port 0), or 0 in host mode.
    public var localPort: Int { Int(boundPort) }

    private func bind(port: Int) -> Bool {
        guard port >= 0, port <= 65535 else { return false }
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
        var ok = false
        var signalled = false
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready:
                ok = true
                if !signalled { signalled = true; ready.signal() }
            case .failed, .cancelled:
                if !signalled { signalled = true; ready.signal() }
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        listener.start(queue: queue)
        if ready.wait(timeout: .now() + 3) == .timedOut || !ok {
            listener.cancel()
            return false
        }
        boundPort = listener.port?.rawValue ?? UInt16(port)
        self.listener = listener
        return true
    }

    public func start(onReceive handler: @escaping (Data) -> Void) {
        lock.lock()
        self.handler = handler
        let isClosed = closed
        lock.unlock()
        if isClosed { return }
        if case let .host(host, port) = mode {
            let connection = NWConnection(host: host, port: port, using: parameters)
            lock.lock()
            current = connection
            connections.append(connection)
            lock.unlock()
            connection.start(queue: queue)
            receiveLoop(connection, learnsSource: false)
        }
    }

    private func accept(_ connection: NWConnection) {
        lock.lock()
        if closed {
            lock.unlock()
            connection.cancel()
            return
        }
        connections.append(connection)
        lock.unlock()
        connection.start(queue: queue)
        receiveLoop(connection, learnsSource: true)
    }

    private func receiveLoop(_ connection: NWConnection, learnsSource: Bool) {
        connection.receiveMessage { [weak self, weak connection] data, _, _, error in
            guard let self, let connection else { return }
            if let data, !data.isEmpty {
                // Listen mode replies to the source of a packet that is MAVLink, not to any stray datagram.
                if learnsSource, !MAVLinkCodec.decodeAll(data).isEmpty {
                    self.lock.lock()
                    self.current = connection
                    self.lock.unlock()
                }
                self.lock.lock()
                let h = self.handler
                let isClosed = self.closed
                self.lock.unlock()
                if !isClosed { h?(data) }
            }
            if error != nil { return }
            self.lock.lock()
            let isClosed = self.closed
            self.lock.unlock()
            if !isClosed { self.receiveLoop(connection, learnsSource: learnsSource) }
        }
    }

    public func send(_ frame: Data) -> Bool {
        lock.lock()
        let connection = closed ? nil : current
        lock.unlock()
        guard let connection else { return false }
        connection.send(content: frame, completion: .contentProcessed { _ in })
        return true
    }

    public func close() {
        lock.lock()
        if closed {
            lock.unlock()
            return
        }
        closed = true
        let all = connections
        connections = []
        current = nil
        let l = listener
        listener = nil
        lock.unlock()
        for c in all { c.cancel() }
        l?.cancel()
    }
}
