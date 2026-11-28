import Foundation
import XCTest
@testable import DroneLinks

/// Golden frame tests for MAVLinkLite against tests/fixtures/mission_core/mavlink_frames.json.
final class MAVLinkCodecTests: XCTestCase {
    private var root: [String: Any] = [:]

    override func setUpWithError() throws {
        let data = try MissionFixturesDroneLinks.data("mavlink_frames.json")
        root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func hexData(_ hex: String) -> Data {
        var out = Data()
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            out.append(UInt8(hex[index..<next], radix: 16)!)
            index = next
        }
        return out
    }

    private func frames(_ key: String) -> [[String: Any]] { root[key] as? [[String: Any]] ?? [] }

    private func layout(_ name: String) -> MAVLinkLayout { MAVLinkCodec.layoutsByName[name]! }

    private func floatValue(_ any: Any, bits: String?) -> Float {
        if let bits { return Float(bitPattern: UInt32(bits, radix: 16)!) }
        if let s = any as? String, s == "NaN" { return Float.nan }
        return Float((any as! NSNumber).doubleValue)
    }

    /// Builds typed values from the fixture's JSON fields, using float_bits for exact float bits.
    private func message(_ name: String, fields: [String: Any], floatBits: [String: String]) -> MAVLinkMessage {
        var out: [String: MAVLinkValue] = [:]
        for f in layout(name).fields {
            guard let raw = fields[f.name] else { continue }
            if f.count == 0 {
                out[f.name] = f.kind == .f32
                    ? .float(floatValue(raw, bits: floatBits[f.name]))
                    : .int((raw as! NSNumber).int64Value)
            } else if f.kind == .char {
                out[f.name] = .string(raw as! String)
            } else if f.kind == .f32 {
                out[f.name] = .floats((raw as! [Any]).map { floatValue($0, bits: nil) })
            } else {
                out[f.name] = .ints((raw as! [NSNumber]).map(\.int64Value))
            }
        }
        return MAVLinkMessage(name, out)
    }

    private func expected(_ entry: [String: Any]) -> MAVLinkMessage {
        message(entry["msg"] as! String, fields: entry["fields"] as! [String: Any],
                floatBits: entry["float_bits"] as? [String: String] ?? [:])
    }

    func testSubsetHasTwentyMessages() {
        XCTAssertEqual(MAVLinkCodec.supportedMessageNames.count, 20)
        XCTAssertEqual(Set(MAVLinkCodec.supportedMessageNames), Set(root["subset"] as! [String]))
        let layouts = root["layouts"] as! [String: [String: Any]]
        for l in MAVLinkLayouts.all {
            XCTAssertEqual(Int(l.id), layouts[l.name]?["id"] as? Int, l.name)
            XCTAssertEqual(Int(l.crcExtra), layouts[l.name]?["crc_extra"] as? Int, l.name)
        }
    }

    func testEveryGoldenFrameEncodesByteIdentical() throws {
        let all = frames("frames")
        XCTAssertGreaterThanOrEqual(all.count, 40)
        for entry in all {
            let name = entry["name"] as! String
            let encoded = MAVLinkCodec.encode(
                expected(entry),
                systemID: UInt8(entry["sysid"] as! Int), componentID: UInt8(entry["compid"] as! Int),
                sequence: UInt8(entry["seq"] as! Int)
            )
            XCTAssertEqual(encoded, hexData(entry["hex"] as! String), name)
        }
    }

    func testEveryGoldenFrameDecodes() throws {
        for entry in frames("frames") {
            let name = entry["name"] as! String
            let decoded = MAVLinkCodec.decodeAll(hexData(entry["hex"] as! String))
            XCTAssertEqual(decoded.count, 1, name)
            guard let frame = decoded.first else { continue }
            XCTAssertEqual(Int(frame.systemID), entry["sysid"] as? Int, name)
            XCTAssertEqual(Int(frame.componentID), entry["compid"] as? Int, name)
            XCTAssertEqual(Int(frame.sequence), entry["seq"] as? Int, name)
            XCTAssertEqual(frame.message.name, entry["msg"] as? String, name)
            for (field, value) in expected(entry).fields {
                XCTAssertEqual(frame.message.fields[field], value, "\(name).\(field)")
            }
        }
    }

    func testDecodedFramesReEncodeToTheSameBytes() {
        for entry in frames("frames") {
            let bytes = hexData(entry["hex"] as! String)
            let frame = MAVLinkCodec.decodeAll(bytes).first
            XCTAssertEqual(frame.flatMap { MAVLinkCodec.encode($0) }, bytes, entry["name"] as? String ?? "")
        }
    }

    func testBadFramesAreSkipped() {
        let bad = frames("bad_frames")
        XCTAssertEqual(bad.count, 6)
        for entry in bad {
            XCTAssertEqual(MAVLinkCodec.decodeAll(hexData(entry["hex"] as! String)).count, 0, entry["name"] as? String ?? "")
        }
    }

    func testExtendedFramesDecodeAndIgnoreExtraBytes() {
        for entry in frames("extended_frames") {
            let name = entry["name"] as! String
            let decoded = MAVLinkCodec.decodeAll(hexData(entry["hex"] as! String))
            XCTAssertEqual(decoded.count, 1, name)
            for (field, value) in expected(entry).fields {
                XCTAssertEqual(decoded.first?.message.fields[field], value, "\(name).\(field)")
            }
        }
    }

    func testStreamDecodesGoodFramesInOrderWholeAndInChunks() {
        let stream = root["stream"] as! [String: Any]
        let bytes = hexData(stream["hex"] as! String)
        let order = stream["decodes"] as! [String]
        let byName = Dictionary(uniqueKeysWithValues: frames("frames").map { ($0["name"] as! String, $0) })
        let want = order.map { byName[$0]! }

        func check(_ got: [MAVLinkFrame], _ label: String) {
            XCTAssertEqual(got.count, want.count, label)
            for (frame, entry) in zip(got, want) {
                XCTAssertEqual(frame.message.name, entry["msg"] as? String, label)
                XCTAssertEqual(Int(frame.sequence), entry["seq"] as? Int, label)
            }
        }
        check(MAVLinkCodec.decodeAll(bytes), "whole")
        for chunk in [1, 3, 7, 16] {
            var parser = MAVLinkParser()
            var got: [MAVLinkFrame] = []
            var i = 0
            while i < bytes.count {
                got += parser.feed(bytes[i..<min(i + chunk, bytes.count)])
                i += chunk
            }
            check(got, "chunk \(chunk)")
        }
    }

    func testPartialFrameWaitsForTheRest() {
        let entry = frames("frames")[1]
        let bytes = hexData(entry["hex"] as! String)
        var parser = MAVLinkParser()
        XCTAssertTrue(parser.feed(bytes.prefix(5)).isEmpty)
        XCTAssertEqual(parser.feed(bytes.dropFirst(5)).count, 1)
    }

    func testParamValueByteWiseAndCCast() {
        for entry in frames("frames") where entry["msg"] as? String == "PARAM_VALUE" {
            let name = entry["name"] as! String
            let value = entry["value"] as! [String: Any]
            let message = MAVLinkCodec.decodeAll(hexData(entry["hex"] as! String))[0].message
            if value["encoding"] as? String == "bytewise" {
                XCTAssertEqual(message.paramValueNumber(byteWise: true), Double(value["int"] as! Int), name)
            } else {
                XCTAssertEqual(message.paramValueNumber(byteWise: false), (value["number"] as! NSNumber).doubleValue, name)
            }
        }
    }

    func testUnknownMessageNameDoesNotEncode() {
        XCTAssertNil(MAVLinkCodec.encode(MAVLinkMessage("NOT_A_MESSAGE"), systemID: 1, componentID: 1, sequence: 0))
    }
}
