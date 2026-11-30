import Foundation
import MissionCore
import Network

/// Failures of `CellularPoster`.
public enum CellularPosterError: Error, Equatable {
    case cleartextRefused
    case badURL
    case timedOut
    case closedEarly
    case badResponse
}

/// A small HTTPS poster on `NWConnection` pinned to one interface type. It carries diagnostics
/// batches over cellular while the default route is a Wi-Fi with no internet. It sends one request
/// per connection and reads only the status line and headers.
public final class CellularPoster: DiagPoster, @unchecked Sendable {
    private let interfaceType: NWInterface.InterfaceType?
    private let allowCleartext: Bool
    private let timeout: TimeInterval
    private let queue = DispatchQueue(label: "flightrisk.cellularposter")

    /// - Parameters:
    ///   - interfaceType: The interface to require. Production uses `.cellular`; tests pass nil so a
    ///     loopback server is reachable.
    ///   - allowCleartext: Permits `http` URLs. Only tests set this.
    ///   - timeout: Seconds allowed for the whole request.
    public init(interfaceType: NWInterface.InterfaceType? = .cellular, allowCleartext: Bool = false, timeout: TimeInterval = 20) {
        self.interfaceType = interfaceType
        self.allowCleartext = allowCleartext
        self.timeout = timeout
    }

    func parameters(tls: Bool) -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        let p = tls ? NWParameters(tls: NWProtocolTLS.Options(), tcp: tcp) : NWParameters(tls: nil, tcp: tcp)
        if let interfaceType { p.requiredInterfaceType = interfaceType }
        return p
    }

    /// The raw HTTP/1.1 request bytes for a request.
    static func encode(_ request: DiagPostRequest, host: String, port: UInt16?) -> Data {
        var lines = ["POST \(path(of: request.url)) HTTP/1.1"]
        lines.append("Host: \(host)\(port.map { ":\($0)" } ?? "")")
        lines.append("Content-Length: \(request.body.count)")
        lines.append("Connection: close")
        for (k, v) in request.headers.sorted(by: { $0.key < $1.key }) {
            let lower = k.lowercased()
            if lower == "host" || lower == "content-length" || lower == "connection" { continue }
            lines.append("\(k.filter { $0 != "\r" && $0 != "\n" }): \(v.filter { $0 != "\r" && $0 != "\n" })")
        }
        var data = Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        data.append(request.body)
        return data
    }

    private static func path(of url: URL) -> String {
        var path = url.path.isEmpty ? "/" : url.path
        if let q = url.query { path += "?\(q)" }
        return path
    }

    /// Parses a status line and headers from the bytes read so far, or nil if they are incomplete.
    static func parseHead(_ data: Data) throws -> DiagPostResponse? {
        guard let end = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        guard let text = String(data: data[..<end.lowerBound], encoding: .utf8) else { throw CellularPosterError.badResponse }
        var lines = text.components(separatedBy: "\r\n")
        let status = lines.removeFirst().split(separator: " ")
        guard status.count >= 2, status[0].hasPrefix("HTTP/"), let code = Int(status[1]) else {
            throw CellularPosterError.badResponse
        }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
            headers[name] = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
        }
        return DiagPostResponse(status: code, headers: headers)
    }

    public func post(_ request: DiagPostRequest) async throws -> DiagPostResponse {
        guard let host = request.url.host, let scheme = request.url.scheme?.lowercased() else {
            throw CellularPosterError.badURL
        }
        let tls = scheme == "https"
        if !tls && !(scheme == "http" && allowCleartext) { throw CellularPosterError.cleartextRefused }
        let explicit = request.url.port.flatMap { UInt16(exactly: $0) }
        guard let port = NWEndpoint.Port(rawValue: explicit ?? (tls ? 443 : 80)) else { throw CellularPosterError.badURL }

        let connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: parameters(tls: tls))
        let payload = Self.encode(request, host: host, port: explicit)
        let exchange = Exchange(connection: connection, queue: queue)
        return try await withTaskCancellationHandler {
            try await exchange.run(payload: payload, timeout: timeout)
        } onCancel: {
            exchange.finish(.failure(CancellationError()))
        }
    }

    /// One request and response on one connection. Resumes its continuation exactly once.
    private final class Exchange: @unchecked Sendable {
        private let connection: NWConnection
        private let queue: DispatchQueue
        private let lock = NSLock()
        private var continuation: CheckedContinuation<DiagPostResponse, Error>?
        private var finished = false
        private var received = Data()

        init(connection: NWConnection, queue: DispatchQueue) {
            self.connection = connection
            self.queue = queue
        }

        func run(payload: Data, timeout: TimeInterval) async throws -> DiagPostResponse {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<DiagPostResponse, Error>) in
                lock.lock()
                if finished {
                    lock.unlock()
                    c.resume(throwing: CancellationError())
                    return
                }
                continuation = c
                lock.unlock()
                connection.stateUpdateHandler = { [weak self] state in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        self.connection.send(content: payload, completion: .contentProcessed { error in
                            if let error { self.finish(.failure(error)) } else { self.receive() }
                        })
                    case .failed(let error):
                        self.finish(.failure(error))
                    case .waiting(let error):
                        // No usable cellular path yet. Fail now so the caller can back off.
                        self.finish(.failure(error))
                    case .cancelled:
                        self.finish(.failure(CellularPosterError.closedEarly))
                    default:
                        break
                    }
                }
                connection.start(queue: queue)
                queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                    self?.finish(.failure(CellularPosterError.timedOut))
                }
            }
        }

        private func receive() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, isComplete, error in
                guard let self else { return }
                if let data { self.received.append(data) }
                do {
                    if let response = try CellularPoster.parseHead(self.received) {
                        self.finish(.success(response))
                        return
                    }
                } catch {
                    self.finish(.failure(error))
                    return
                }
                if let error { self.finish(.failure(error)); return }
                if isComplete || self.received.count > 64 * 1024 {
                    self.finish(.failure(CellularPosterError.closedEarly))
                    return
                }
                self.receive()
            }
        }

        func finish(_ result: Result<DiagPostResponse, Error>) {
            lock.lock()
            if finished { lock.unlock(); return }
            finished = true
            let c = continuation
            continuation = nil
            lock.unlock()
            connection.stateUpdateHandler = nil
            connection.cancel()
            c?.resume(with: result)
        }
    }
}
