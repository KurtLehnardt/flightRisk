import Foundation
import MissionCore
import Network
import XCTest
@testable import DroneLinks

final class UploadRouteTests: XCTestCase {
    private final class FakeWatch: PathWatch {
        var current: PathSnapshot
        init(_ s: PathSnapshot) { current = s }
        func start(_ handler: @escaping @Sendable (PathSnapshot) -> Void) {}
        func stop() {}
    }

    private final class FakePoster: DiagPoster, @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        let status: Int
        init(status: Int) { self.status = status }
        var calls: Int { lock.lock(); defer { lock.unlock() }; return count }
        func post(_ request: DiagPostRequest) async throws -> DiagPostResponse {
            lock.lock(); count += 1; lock.unlock()
            return DiagPostResponse(status: status)
        }
    }

    private func snap(wifi: Bool = true, cell: Bool, internet: Bool) -> PathSnapshot {
        PathSnapshot(wifiAvailable: wifi, cellularAvailable: cell, defaultPathHasInternet: internet)
    }

    private let request = DiagPostRequest(url: URL(string: "https://example.invalid/loki")!, headers: [:], body: Data("x".utf8))

    func testChoiceTable() {
        XCTAssertEqual(UploadRoute.choose(snap(cell: true, internet: true)), .defaultRoute)
        XCTAssertEqual(UploadRoute.choose(snap(cell: false, internet: true)), .defaultRoute)
        XCTAssertEqual(UploadRoute.choose(snap(cell: true, internet: false)), .cellular)
        XCTAssertEqual(UploadRoute.choose(snap(cell: false, internet: false)), .defaultRoute)
    }

    func testRoutesFollowTheLatestSnapshot() async throws {
        let watch = FakeWatch(snap(cell: true, internet: true))
        let d = FakePoster(status: 200), c = FakePoster(status: 204)
        let route = UploadRoute(pathWatch: watch, defaultPoster: d, cellularPoster: c)
        var r = try await route.post(request)
        XCTAssertEqual(r.status, 200)
        watch.current = snap(cell: true, internet: false)
        r = try await route.post(request)
        XCTAssertEqual(r.status, 204)
        watch.current = snap(cell: true, internet: true)
        r = try await route.post(request)
        XCTAssertEqual(r.status, 200)
        XCTAssertEqual(d.calls, 2)
        XCTAssertEqual(c.calls, 1)
    }

    func testCellularPosterRequiresCellularByDefaultAndRefusesCleartext() async {
        XCTAssertEqual(CellularPoster().parameters(tls: true).requiredInterfaceType, .cellular)
        let http = DiagPostRequest(url: URL(string: "http://127.0.0.1:1/x")!, headers: [:], body: Data())
        do {
            _ = try await CellularPoster().post(http)
            XCTFail("expected refusal")
        } catch {
            XCTAssertEqual(error as? CellularPosterError, .cleartextRefused)
        }
    }

    func testEncodeBuildsAnHttpRequest() {
        let req = DiagPostRequest(url: URL(string: "https://h.example/a/b?c=1")!, headers: ["X-A": "1", "Content-Length": "99"], body: Data("hi".utf8))
        let text = String(decoding: CellularPoster.encode(req, host: "h.example", port: nil), as: UTF8.self)
        XCTAssertTrue(text.hasPrefix("POST /a/b?c=1 HTTP/1.1\r\nHost: h.example\r\nContent-Length: 2\r\n"))
        XCTAssertTrue(text.contains("X-A: 1\r\n"))
        XCTAssertFalse(text.contains("99"))
        XCTAssertTrue(text.hasSuffix("\r\n\r\nhi"))
    }

    func testParseHeadWaitsForTheFullHead() throws {
        XCTAssertNil(try CellularPoster.parseHead(Data("HTTP/1.1 200 OK\r\nA: b".utf8)))
        let r = try CellularPoster.parseHead(Data("HTTP/1.1 429 Too Many\r\nRetry-After: 30\r\n\r\nbody".utf8))
        XCTAssertEqual(r?.status, 429)
        XCTAssertEqual(r?.header("retry-after"), "30")
        XCTAssertThrowsError(try CellularPoster.parseHead(Data("garbage\r\n\r\n".utf8)))
    }

    /// A one-shot HTTP server on loopback.
    private final class LoopbackServer: @unchecked Sendable {
        let listener: NWListener
        private let lock = NSLock()
        private var received = Data()
        var body: Data { lock.lock(); defer { lock.unlock() }; return received }
        init() throws {
            let p = NWParameters.tcp
            p.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            listener = try NWListener(using: p)
        }
        func start() async throws -> UInt16 {
            listener.newConnectionHandler = { [weak self] conn in
                conn.start(queue: .global())
                self?.read(conn)
            }
            return try await withCheckedThrowingContinuation { c in
                let once = NSLock(); var done = false
                listener.stateUpdateHandler = { [listener] state in
                    once.lock(); defer { once.unlock() }
                    if done { return }
                    switch state {
                    case .ready: done = true; c.resume(returning: listener.port!.rawValue)
                    case .failed(let e): done = true; c.resume(throwing: e)
                    default: break
                    }
                }
                listener.start(queue: .global())
            }
        }
        private func read(_ conn: NWConnection) {
            conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, _, _ in
                guard let self, let data else { return }
                self.lock.lock(); self.received.append(data); let have = self.received; self.lock.unlock()
                if let end = have.range(of: Data("\r\n\r\n".utf8)),
                   String(decoding: have[..<end.lowerBound], as: UTF8.self).contains("Content-Length: 5"),
                   have.count - end.upperBound >= 5 {
                    let reply = "HTTP/1.1 429 Too Many Requests\r\nRetry-After: 7\r\nContent-Length: 0\r\n\r\n"
                    conn.send(content: Data(reply.utf8), completion: .contentProcessed { _ in conn.cancel() })
                } else {
                    self.read(conn)
                }
            }
        }
    }

    func testPosterTalksToALoopbackServer() async throws {
        let server = try LoopbackServer()
        let port = try await server.start()
        defer { server.listener.cancel() }
        let host = MissionFixturesDroneLinks.requireLoopback("127.0.0.1")
        let poster = CellularPoster(interfaceType: nil, allowCleartext: true, timeout: 10)
        let req = DiagPostRequest(url: URL(string: "http://\(host):\(port)/loki/api/v1/push")!, headers: ["Authorization": "Basic dGVzdA=="], body: Data("hello".utf8))
        let r = try await poster.post(req)
        XCTAssertEqual(r.status, 429)
        XCTAssertEqual(r.header("Retry-After"), "7")
        let sent = String(decoding: server.body, as: UTF8.self)
        XCTAssertTrue(sent.hasPrefix("POST /loki/api/v1/push HTTP/1.1"))
        XCTAssertTrue(sent.contains("Authorization: Basic dGVzdA=="))
        XCTAssertTrue(sent.hasSuffix("hello"))
    }
}
