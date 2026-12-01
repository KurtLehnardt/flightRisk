import Darwin
import Foundation

/// How the loopback Tello answers one command: `text` after `delayMs`, or never when `text` is nil.
struct TelloReply {
    var text: String?
    var delayMs: Int = 0

    init(_ text: String?, delayMs: Int = 0) {
        self.text = text
        self.delayMs = delayMs
    }
}

/// A fake Tello on a loopback address, for the adapter's tests. It answers commands on one UDP socket, streams
/// state packets to a port and can send raw video bytes. It binds only an address that the fixtures guard accepts.
final class LoopbackTello: @unchecked Sendable {
    private let lock = NSLock()
    private var _received: [String] = []
    private var _handler: @Sendable (String) -> TelloReply = { _ in TelloReply("ok") }
    private var _height = 80
    private var _tof: Int? = 88
    private var _battery = 90
    private var _tempHigh: Int? = 62
    private var _streamState = true
    private var _statePort = 0
    private var _stateIntervalMs = 60
    private var running = true

    let host: String
    private let commandFd: Int32
    private let sendFd: Int32
    let commandPort: Int

    init(host: String = "127.0.0.1") {
        let loopback = MissionFixturesDroneLinks.requireLoopback(host)
        let command = Self.udpSocket()
        var addr = Self.address(loopback, 0)
        withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = bind(command, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = getsockname(command, $0, &len) }
        }
        var timeout = timeval(tv_sec: 0, tv_usec: 50_000)
        setsockopt(command, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        self.host = loopback
        self.commandFd = command
        self.sendFd = Self.udpSocket()
        self.commandPort = Int(UInt16(bigEndian: bound.sin_port))
        Thread.detachNewThread { [self] in commandLoop() }
        Thread.detachNewThread { [self] in stateLoop() }
    }

    private static func udpSocket() -> Int32 { socket(AF_INET, SOCK_DGRAM, 0) }

    private static func address(_ host: String, _ port: Int) -> sockaddr_in {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(port).bigEndian
        inet_pton(AF_INET, host, &addr.sin_addr)
        return addr
    }

    private func sendTo(_ fd: Int32, _ bytes: [UInt8], _ addr: sockaddr_in) {
        var a = addr
        withUnsafePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                _ = sendto(fd, bytes, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
    }

    private func commandLoop() {
        var buffer = [UInt8](repeating: 0, count: 1024)
        while isRunning {
            var peer = sockaddr_in()
            var peerLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &peer) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(commandFd, &buffer, buffer.count, 0, $0, &peerLen) }
            }
            if n <= 0 { continue }
            let text = String(decoding: buffer[0..<n], as: UTF8.self)
            lock.lock(); _received.append(text); let handler = _handler; lock.unlock()
            // A real Tello never answers rc or emergency, so neither does this one.
            if text.hasPrefix("rc ") || text == "emergency" { continue }
            let target = peer
            Thread.detachNewThread { [self] in
                let reply = handler(text)
                if reply.delayMs > 0 { Thread.sleep(forTimeInterval: Double(reply.delayMs) / 1000) }
                if let t = reply.text, isRunning { sendTo(commandFd, Array(t.utf8), target) }
            }
        }
    }

    private func stateLoop() {
        while isRunning {
            lock.lock(); let interval = _stateIntervalMs; lock.unlock()
            Thread.sleep(forTimeInterval: Double(interval) / 1000)
            lock.lock()
            let port = _statePort, on = _streamState, h = _height, tof = _tof ?? 0, bat = _battery
            let tempField = _tempHigh.map { "temph:\($0);" } ?? ""
            lock.unlock()
            if port == 0 || !on { continue }
            let text = "mid:-1;x:0;y:0;z:0;pitch:0;roll:0;yaw:0;vgx:0;vgy:0;vgz:0;templ:60;" + tempField +
                "tof:\(tof);h:\(h);bat:\(bat);baro:1.0;time:0;agx:0.0;agy:0.0;agz:-1000.0;"
            sendTo(sendFd, Array(text.utf8), Self.address(host, port))
        }
    }

    private var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return running }

    var received: [String] { lock.lock(); defer { lock.unlock() }; return _received }
    var handler: @Sendable (String) -> TelloReply {
        get { lock.lock(); defer { lock.unlock() }; return _handler }
        set { lock.lock(); _handler = newValue; lock.unlock() }
    }
    /// The `temph` the state packets carry; nil leaves the field out, as a drone that never reports one would.
    var tempHigh: Int? { get { lock.lock(); defer { lock.unlock() }; return _tempHigh } set { lock.lock(); _tempHigh = newValue; lock.unlock() } }
    var height: Int { get { lock.lock(); defer { lock.unlock() }; return _height } set { lock.lock(); _height = newValue; lock.unlock() } }
    var tof: Int? { get { lock.lock(); defer { lock.unlock() }; return _tof } set { lock.lock(); _tof = newValue; lock.unlock() } }
    var streamState: Bool { get { lock.lock(); defer { lock.unlock() }; return _streamState } set { lock.lock(); _streamState = newValue; lock.unlock() } }

    /// Streams state packets to the adapter's state port, one every `intervalMs`.
    func streamStateTo(_ port: Int, intervalMs: Int = 60) {
        lock.lock(); _stateIntervalMs = intervalMs; _statePort = port; lock.unlock()
    }

    func sendVideo(to port: Int, _ bytes: [UInt8]) {
        sendTo(sendFd, bytes, Self.address(host, port))
    }

    func commands(startingWith prefix: String) -> [String] { received.filter { $0.hasPrefix(prefix) } }

    func close() {
        lock.lock(); running = false; lock.unlock()
        Darwin.close(commandFd)
        Darwin.close(sendFd)
    }
}
