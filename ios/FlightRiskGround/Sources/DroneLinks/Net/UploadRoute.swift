import Foundation
import MissionCore

/// Which route a diagnostics upload takes.
public enum UploadRouteChoice: Equatable, Sendable {
    /// `URLSession` on the system default route.
    case defaultRoute
    /// The cellular-only poster.
    case cellular
}

/// `DiagPoster` over `URLSession` on the default route.
public struct URLSessionPoster: DiagPoster {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func post(_ request: DiagPostRequest) async throws -> DiagPostResponse {
        var r = URLRequest(url: request.url)
        r.httpMethod = "POST"
        for (k, v) in request.headers { r.setValue(v, forHTTPHeaderField: k) }
        r.httpBody = request.body
        let (_, response) = try await session.data(for: r)
        guard let http = response as? HTTPURLResponse else { throw CellularPosterError.badResponse }
        var headers: [String: String] = [:]
        for (k, v) in http.allHeaderFields { headers["\(k)"] = "\(v)" }
        return DiagPostResponse(status: http.statusCode, headers: headers)
    }
}

/// Chooses between the default route and the cellular poster for each request, from the latest
/// path snapshot. The drone link stays on Wi-Fi; only uploads move.
public final class UploadRoute: DiagPoster, @unchecked Sendable {
    private let pathWatch: PathWatch
    private let defaultPoster: DiagPoster
    private let cellularPoster: DiagPoster

    public init(pathWatch: PathWatch, defaultPoster: DiagPoster = URLSessionPoster(), cellularPoster: DiagPoster = CellularPoster()) {
        self.pathWatch = pathWatch
        self.defaultPoster = defaultPoster
        self.cellularPoster = cellularPoster
    }

    /// Cellular only when the default path has no internet and cellular is available. In every
    /// other case, including both paths being down, the default route is used.
    public static func choose(_ snapshot: PathSnapshot) -> UploadRouteChoice {
        if !snapshot.defaultPathHasInternet && snapshot.cellularAvailable { return .cellular }
        return .defaultRoute
    }

    public var currentChoice: UploadRouteChoice { Self.choose(pathWatch.current) }

    public func post(_ request: DiagPostRequest) async throws -> DiagPostResponse {
        switch currentChoice {
        case .defaultRoute: return try await defaultPoster.post(request)
        case .cellular: return try await cellularPoster.post(request)
        }
    }
}
