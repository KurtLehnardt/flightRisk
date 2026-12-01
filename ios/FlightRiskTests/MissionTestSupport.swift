import CoreGraphics
import Darwin
import DroneLinks
import Foundation
import MissionCore
import XCTest
@testable import FlightRisk

/// Test doubles for the phone mission. Every socket here is loopback: `requireLoopback` stops the test process at any
/// other address, so no test can reach a real drone.
enum MissionTestNet {
    static func requireLoopback(_ host: String) -> String {
        precondition(["127.0.0.1", "::1", "10.0.2.2"].contains(host), "Refusing non-loopback test address: \(host)")
        return host
    }
}

/// A fake Tello on loopback: it answers every command with `ok`, streams state packets to a port, and sends video bytes.
final class MissionLoopbackTello: @unchecked Sendable {
    private let lock = NSLock()
    private var received: [String] = []
    private var statePort = 0
    private var running = true
    private let commandFd: Int32
    private let sendFd: Int32
    let host = "127.0.0.1"
    let commandPort: Int

    init() {
        let command = socket(AF_INET, SOCK_DGRAM, 0)
        var addr = Self.address(0)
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
        commandFd = command
        sendFd = socket(AF_INET, SOCK_DGRAM, 0)
        commandPort = Int(UInt16(bigEndian: bound.sin_port))
        Thread.detachNewThread { [self] in commandLoop() }
        Thread.detachNewThread { [self] in stateLoop() }
    }

    private static func address(_ port: Int) -> sockaddr_in {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(port).bigEndian
        inet_pton(AF_INET, MissionTestNet.requireLoopback("127.0.0.1"), &addr.sin_addr)
        return addr
    }

    private var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return running }

    private func send(_ fd: Int32, _ bytes: [UInt8], _ addr: sockaddr_in) {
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
            lock.lock(); received.append(text); lock.unlock()
            if text.hasPrefix("rc ") || text == "emergency" { continue }
            send(commandFd, Array("ok".utf8), peer)
        }
    }

    private func stateLoop() {
        while isRunning {
            Thread.sleep(forTimeInterval: 0.06)
            lock.lock(); let port = statePort; lock.unlock()
            if port == 0 { continue }
            let text = "mid:-1;x:0;y:0;z:0;pitch:0;roll:0;yaw:0;vgx:0;vgy:0;vgz:0;templ:60;temph:62;" +
                "tof:88;h:80;bat:90;baro:1.0;time:0;agx:0.0;agy:0.0;agz:-1000.0;"
            send(sendFd, Array(text.utf8), Self.address(port))
        }
    }

    func streamStateTo(_ port: Int) { lock.lock(); statePort = port; lock.unlock() }
    func sendVideo(to port: Int) { send(sendFd, [0, 0, 0, 1, 0x65, 1, 2, 3], Self.address(port)) }
    func commands(startingWith prefix: String) -> [String] {
        lock.lock(); defer { lock.unlock() }
        return received.filter { $0.hasPrefix(prefix) }
    }

    func close() {
        lock.lock(); running = false; lock.unlock()
        Darwin.close(commandFd)
        Darwin.close(sendFd)
    }
}

/// Links a saved Tello to the loopback fake instead of a drone.
final class LoopbackLinker: DroneLinker, @unchecked Sendable {
    let tello: MissionLoopbackTello
    init(_ tello: MissionLoopbackTello) { self.tello = tello }

    func connect(runner: MissionRunner, profile: DroneProfile, videoPort: Int) async -> Bool {
        guard profile.type == .tello else { return false }
        let config = TelloConfig(host: tello.host, commandPort: tello.commandPort, statePort: 0, videoPort: 0)
        guard await runner.addTello(id: profile.id, config: config, settlePollMs: 10) else { return false }
        tello.streamStateTo(await runner.telloStatePort(profile.id))
        let port = await runner.telloVideoPort(profile.id)
        tello.sendVideo(to: port)
        tello.sendVideo(to: port)
        return true
    }
}

@MainActor
final class FakeBearings: PhoneBearings {
    var heading = 90.0
    var spot: Spot?
    func headingDeg() async -> Double { heading }
    func position() async -> Spot? { spot }
}

@MainActor
final class FakeExporter: LogExporter {
    var exports = 0
    func export() -> Bool { exports += 1; return true }
}

enum MissionTestImage {
    static func make() -> CGImage {
        let space = CGColorSpaceCreateDeviceRGB()
        let context = CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.6, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        return context.makeImage()!
    }
}
