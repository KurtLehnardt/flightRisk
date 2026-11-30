import Foundation
import XCTest
@testable import MissionCore

/// Reads a golden fixture into plain Foundation values and converts them to the checks' inputs.
enum CheckFixtures {
    typealias JSON = [String: Any]

    static func load(_ name: String) throws -> JSON {
        let data = try MissionFixturesMissionCore.data(name)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? JSON)
    }

    /// A JSON value as a `CheckValue`. Numbers are read as doubles; booleans are told apart from numbers.
    static func value(_ any: Any?) -> CheckValue {
        switch any {
        case nil, is NSNull: return .null
        case let n as NSNumber:
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return .bool(n.boolValue) }
            return .number(n.doubleValue)
        case let s as String: return .string(s)
        case let l as [Any]: return .list(l.map { value($0) })
        case let o as JSON: return .object(o.mapValues { value($0) })
        default: return .null
        }
    }

    static func double(_ any: Any?) -> Double? {
        guard let n = any as? NSNumber else { return nil }
        return n.doubleValue
    }

    static func int(_ any: Any?) -> Int? { double(any).map { Int($0) } }

    /// A parameter reader over a fixture's `params`: a name that is not listed is unreadable.
    static func reader(_ params: JSON) -> (String) -> Double? { { double(params[$0]) } }

    static func date(_ text: String) -> Date {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: text)!
    }
}
