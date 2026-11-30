import Foundation
import Network
import XCTest
@testable import DroneLinks

/// A scripted ArduCopter or PX4 for tests, with no I/O: it answers the frames the client sends, the way the
/// transcripts say the autopilots answer. Faults are switches on the object. It speaks only the client's message
/// subset. One lock covers all state, because a server thread and the test both use it.
final class LoopbackVehicle: @unchecked Sendable {
    let autopilot: Autopilot
    private let sysid: Int
    private let compid: Int
    private let lock = NSLock()

    // State.
    var customMode: Int64
    var armed = false
    var home: (Int, Int)? = (406_894_000, -1_117_310_000)
    var params: [String: (Double, Int)] = [:]
    var receivedItems: [[Double]] = []
    var receivedCommands: [Int] = []
    var heartbeatsReceived = 0
    var lat = 406_894_000
    var lon = -1_117_310_000
    var relAltMm = 0
    var batteryPct = 80

    // Faults.
    /// Command numbers answered with this MAV_RESULT instead of being executed.
    var refuse: [Int: Int] = [:]
    /// Number of commands to leave unanswered.
    var ignoreCommands = 0
    /// Answers parameter reads of unknown names with PARAM_ERROR (ArduCopter 4.7); otherwise silence.
    var paramErrors = false
    /// MISSION_ACK result sent at the end of an upload (0 accepted).
    var missionAckResult = 0

    private var expectedCount = 0
    private var itemsSoFar = 0
    private var uploading = false
    private var missionTotal = 0
    private var seq = 0

    init(_ autopilot: Autopilot, sysid: Int = 1, compid: Int = 1) {
        self.autopilot = autopilot
        self.sysid = sysid
        self.compid = compid
        self.customMode = autopilot == .ardupilot ? 0 : 196_608
    }

    /// Runs `block` with the state locked.
    func read<R>(_ block: () -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return block()
    }

    private func frame(_ name: String, _ fields: [String: MAVLinkValue]) -> Data {
        defer { seq += 1 }
        return MavFx.encode(MAVLinkMessage(name, fields), sysid: sysid, compid: compid, seq: seq)
    }

    private func i(_ v: Int) -> MAVLinkValue { .int(Int64(v)) }

    private func baseMode() -> Int { 1 | (armed ? 128 : 0) }

    func heartbeat() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return heartbeatLocked()
    }

    private func heartbeatLocked() -> Data {
        frame("HEARTBEAT", [
            "type": i(2), "autopilot": i(autopilot.id), "base_mode": i(baseMode()), "custom_mode": .int(customMode),
            "system_status": i(4), "mavlink_version": i(3),
        ])
    }

    /// The telemetry frames a vehicle streams once the client asked for intervals.
    func telemetry() -> [Data] {
        lock.lock()
        defer { lock.unlock() }
        return [
            frame("GLOBAL_POSITION_INT", ["time_boot_ms": i(1000), "lat": i(lat), "lon": i(lon), "alt": i(1_600_000), "relative_alt": i(relAltMm), "hdg": i(9000)]),
            frame("SYS_STATUS", ["voltage_battery": i(15_800), "battery_remaining": i(batteryPct)]),
            frame("GPS_RAW_INT", ["fix_type": i(3), "lat": i(lat), "lon": i(lon), "satellites_visible": i(12)]),
            frame("EXTENDED_SYS_STATE", ["landed_state": i(relAltMm > 500 ? 2 : 1)]),
            frame("MISSION_CURRENT", ["seq": i(0), "total": i(missionTotal)]),
        ]
    }

    private func ack(_ command: Int, _ result: Int) -> Data {
        frame("COMMAND_ACK", ["command": i(command), "result": i(result), "target_system": i(255), "target_component": i(190)])
    }

    private func modeFrom(_ p2: Int, _ p3: Int) -> Int64 {
        autopilot == .ardupilot ? Int64(p2) : (Int64(p2) << 16) | (Int64(p3) << 24)
    }

    private func modeFor(_ role: ModeRole) -> Int64 {
        MavModes.table(autopilot).filter { $0.value.role == role }.keys.min()!
    }

    private func paramFrame(_ name: String) -> Data? {
        guard let (value, type) = params[name] else { return nil }
        let raw: Float = autopilot == .px4 && type != 9 ? Float(bitPattern: UInt32(truncatingIfNeeded: Int(value))) : Float(value)
        return frame("PARAM_VALUE", [
            "param_id": .string(name), "param_value": .float(raw), "param_type": i(type),
            "param_count": i(params.count), "param_index": i(65_535),
        ])
    }

    /// Handles the frames of one chunk from the client and returns the frames the vehicle answers with.
    func receive(_ frames: [MAVLinkFrame]) -> [Data] {
        lock.lock()
        defer { lock.unlock() }
        var out: [Data] = []
        for f in frames {
            let m = f.message
            switch m.name {
            case "HEARTBEAT":
                heartbeatsReceived += 1
                out.append(heartbeatLocked())
            case "COMMAND_LONG": out += command(m)
            case "PARAM_REQUEST_READ": out += paramRead(m.string("param_id") ?? "")
            case "MISSION_COUNT": out += missionCount(Int(m.int("count") ?? 0))
            case "MISSION_ITEM_INT": out += missionItem(m)
            default: break
            }
        }
        return out
    }

    func receive(_ data: Data) -> [Data] { receive(MAVLinkCodec.decodeAll(data)) }

    private func paramRead(_ name: String) -> [Data] {
        if let f = paramFrame(name) { return [f] }
        if paramErrors {
            return [frame("PARAM_ERROR", ["target_system": i(255), "target_component": i(190), "param_id": .string(name), "param_index": i(-1), "error": i(1)])]
        }
        return []
    }

    private func missionCount(_ count: Int) -> [Data] {
        if missionAckResult != 0 {
            return [frame("MISSION_ACK", ["target_system": i(255), "target_component": i(190), "type": i(missionAckResult)])]
        }
        expectedCount = count
        itemsSoFar = 0
        uploading = true
        receivedItems.removeAll()
        return [request(0)]
    }

    private func request(_ seq: Int) -> Data {
        let name = autopilot == .ardupilot ? "MISSION_REQUEST" : "MISSION_REQUEST_INT"
        return frame(name, ["target_system": i(255), "target_component": i(190), "seq": i(seq)])
    }

    private func missionItem(_ m: MAVLinkMessage) -> [Data] {
        if !uploading { return [] }
        let s = Int(m.int("seq") ?? 0)
        if s != itemsSoFar { return [request(itemsSoFar)] }
        // seq, frame, command, x, y, z, param4
        receivedItems.append([Double(s), Double(m.int("frame") ?? 0), Double(m.int("command") ?? 0), Double(m.int("x") ?? 0), Double(m.int("y") ?? 0), Double(m.float("z") ?? 0), Double(m.float("param4") ?? 0)])
        itemsSoFar += 1
        if itemsSoFar < expectedCount { return [request(itemsSoFar)] }
        uploading = false
        missionTotal = expectedCount
        return [frame("MISSION_ACK", ["target_system": i(255), "target_component": i(190), "type": i(0)])]
    }

    private func command(_ m: MAVLinkMessage) -> [Data] {
        if Int(m.int("target_system") ?? 0) != sysid { return [] }
        let cmd = Int(m.int("command") ?? 0)
        receivedCommands.append(cmd)
        if ignoreCommands > 0 {
            ignoreCommands -= 1
            return []
        }
        if let r = refuse[cmd] { return [ack(cmd, r)] }
        let p1 = m.float("param1") ?? 0
        let p2 = Int(m.float("param2") ?? 0)
        let p3 = Int(m.float("param3") ?? 0)
        switch cmd {
        case MavIds.cmdSetMessageInterval: return [ack(cmd, 0)]
        case MavIds.cmdRequestMessage: return requestMessage(cmd, Int(p1))
        case MavIds.cmdDoSetMode:
            customMode = modeFrom(p2, p3)
            return [ack(cmd, 0)]
        case MavIds.cmdComponentArmDisarm:
            armed = p1 == 1
            return [ack(cmd, 0)]
        case MavIds.cmdMissionStart:
            if !armed { return [ack(cmd, 2)] }
            customMode = modeFor(.mission)
            return [ack(cmd, 0)]
        case MavIds.cmdNavReturnToLaunch:
            customMode = modeFor(.return)
            return [ack(cmd, 0)]
        case MavIds.cmdNavLand:
            customMode = modeFor(.land)
            return [ack(cmd, 0)]
        default: return [ack(cmd, 3)]
        }
    }

    private func requestMessage(_ cmd: Int, _ msgid: Int) -> [Data] {
        switch msgid {
        case MavIds.msgHomePosition:
            guard let h = home else { return [ack(cmd, autopilot == .px4 ? 2 : 0)] }
            let homeFrame = frame("HOME_POSITION", ["latitude": i(h.0), "longitude": i(h.1), "altitude": i(1_600_000), "q": .floats([1, 0, 0, 0])])
            return autopilot == .px4 ? [homeFrame, ack(cmd, 0)] : [ack(cmd, 0), homeFrame]
        case MavIds.msgAutopilotVersion:
            let version: Int64 = autopilot == .px4 ? 17_891_583 : 67_503_103
            return [ack(cmd, 0), frame("AUTOPILOT_VERSION", ["capabilities": .int(65_007), "flight_sw_version": .int(version)])]
        default: return [ack(cmd, 3)]
        }
    }
}

// MARK: BSD socket servers (test only, loopback only)

private func loopbackAddress(port: UInt16) -> sockaddr_in {
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = port.bigEndian
    addr.sin_addr.s_addr = inet_addr(MissionFixturesDroneLinks.requireLoopback("127.0.0.1"))
    return addr
}

private func boundPort(_ fd: Int32) -> UInt16 {
    var addr = sockaddr_in()
    var len = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
    }
    return UInt16(bigEndian: addr.sin_port)
}

private func setReceiveTimeout(_ fd: Int32) {
    var tv = timeval(tv_sec: 0, tv_usec: 100_000)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
}

/// Serves a `LoopbackVehicle` over UDP on 127.0.0.1.
final class UdpLoopbackServer: @unchecked Sendable {
    private let vehicle: LoopbackVehicle
    private let fd: Int32
    let port: Int
    private let lock = NSLock()
    private var closed = false
    private var peer: sockaddr_in?
    private var thread: Thread!

    init(_ vehicle: LoopbackVehicle) {
        self.vehicle = vehicle
        let sock = socket(AF_INET, SOCK_DGRAM, 0)
        var addr = loopbackAddress(port: 0)
        _ = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        fd = sock
        port = Int(boundPort(sock))
        setReceiveTimeout(sock)
        thread = Thread { [unowned self] in self.loop() }
        thread.start()
    }

    private var isClosed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return closed
    }

    private func loop() {
        var buf = [UInt8](repeating: 0, count: 2048)
        while !isClosed {
            var from = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &from) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buf, buf.count, 0, $0, &len) }
            }
            if n <= 0 { continue }
            lock.lock()
            peer = from
            lock.unlock()
            for reply in vehicle.receive(Data(buf[0..<n])) { sendToPeer(reply) }
        }
    }

    private func sendToPeer(_ bytes: Data) {
        lock.lock()
        let to = peer
        let isClosed = closed
        lock.unlock()
        guard var to, !isClosed else { return }
        bytes.withUnsafeBytes { raw in
            _ = withUnsafePointer(to: &to) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, raw.baseAddress, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    /// Sends the vehicle's heartbeat and telemetry to the client's address.
    func pushTelemetry() {
        sendToPeer(vehicle.heartbeat())
        for f in vehicle.telemetry() { sendToPeer(f) }
    }

    /// Speaks first to a client that is listening on `clientPort` (listen mode).
    func speakTo(clientPort: Int) {
        lock.lock()
        peer = loopbackAddress(port: UInt16(clientPort))
        lock.unlock()
        sendToPeer(vehicle.heartbeat())
    }

    func close() {
        lock.lock()
        if closed {
            lock.unlock()
            return
        }
        closed = true
        lock.unlock()
        while !thread.isFinished { usleep(10_000) }
        Darwin.close(fd)
    }
}

/// Serves a `LoopbackVehicle` over TCP on 127.0.0.1, one client at a time.
final class TcpLoopbackServer: @unchecked Sendable {
    private let vehicle: LoopbackVehicle
    private let listenFd: Int32
    let port: Int
    private let lock = NSLock()
    private var closed = false
    private var clientFd: Int32 = -1
    private var thread: Thread!

    init(_ vehicle: LoopbackVehicle) {
        self.vehicle = vehicle
        let sock = socket(AF_INET, SOCK_STREAM, 0)
        var one: Int32 = 1
        setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = loopbackAddress(port: 0)
        _ = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        listen(sock, 1)
        listenFd = sock
        port = Int(boundPort(sock))
        setReceiveTimeout(sock)
        thread = Thread { [unowned self] in self.loop() }
        thread.start()
    }

    private var isClosed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return closed
    }

    private func loop() {
        // accept() honours SO_RCVTIMEO on Darwin, so the loop can notice a close.
        var client: Int32 = -1
        while !isClosed && client < 0 {
            client = accept(listenFd, nil, nil)
        }
        if client < 0 { return }
        lock.lock()
        clientFd = client
        lock.unlock()
        setReceiveTimeout(client)
        var parser = MAVLinkParser()
        var buf = [UInt8](repeating: 0, count: 512)
        while !isClosed {
            let n = read(client, &buf, buf.count)
            if n == 0 { break }
            if n < 0 { continue }
            let frames = parser.feed(Data(buf[0..<n]))
            if frames.isEmpty { continue }
            for reply in vehicle.receive(frames) { write(reply) }
        }
    }

    private func write(_ bytes: Data) {
        lock.lock()
        let fd = clientFd
        lock.unlock()
        guard fd >= 0 else { return }
        bytes.withUnsafeBytes { _ = Darwin.write(fd, $0.baseAddress, bytes.count) }
    }

    func pushTelemetry() {
        write(vehicle.heartbeat())
        for f in vehicle.telemetry() { write(f) }
    }

    func close() {
        lock.lock()
        if closed {
            lock.unlock()
            return
        }
        closed = true
        lock.unlock()
        while !thread.isFinished { usleep(10_000) }
        if clientFd >= 0 { Darwin.close(clientFd) }
        Darwin.close(listenFd)
    }
}

/// MAVLink over TCP, for SITL (`tcpout://127.0.0.1:5760`) and the loopback vehicle. Test only: it refuses any
/// non-loopback host, so it can never reach a drone.
final class TcpMavTransport: MavTransport, @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "mavlink-tcp-test")
    private let lock = NSLock()
    private var handler: ((Data) -> Void)?
    private var closed = false

    init(host: String, port: Int) {
        let h = MissionFixturesDroneLinks.requireLoopback(host)
        connection = NWConnection(host: NWEndpoint.Host(h), port: NWEndpoint.Port(rawValue: UInt16(port))!, using: .tcp)
    }

    var isListening: Bool { false }
    var isStream: Bool { true }

    func start(onReceive handler: @escaping (Data) -> Void) {
        lock.lock()
        self.handler = handler
        lock.unlock()
        connection.start(queue: queue)
        receiveLoop()
    }

    private func receiveLoop() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 2048) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.lock.lock()
                let h = self.handler
                self.lock.unlock()
                h?(data)
            }
            if error != nil || isComplete { return }
            self.lock.lock()
            let isClosed = self.closed
            self.lock.unlock()
            if !isClosed { self.receiveLoop() }
        }
    }

    func send(_ frame: Data) -> Bool {
        lock.lock()
        let isClosed = closed
        lock.unlock()
        if isClosed { return false }
        connection.send(content: frame, completion: .contentProcessed { _ in })
        return true
    }

    func close() {
        lock.lock()
        closed = true
        lock.unlock()
        connection.cancel()
    }
}
