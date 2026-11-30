import CoreVideo
import Foundation
import XCTest
@testable import DroneLinks

private func hex(_ s: String) -> Data {
    var data = Data(capacity: s.count / 2)
    var index = s.startIndex
    while index < s.endIndex {
        let next = s.index(index, offsetBy: 2)
        data.append(UInt8(s[index..<next], radix: 16)!)
        index = next
    }
    return data
}

/// Splits an Annex B stream into NAL units without start codes.
private func splitAnnexB(_ data: Data) -> [Data] {
    let bytes = [UInt8](data)
    var starts: [(code: Int, payload: Int)] = []
    var i = 0
    while i + 3 <= bytes.count {
        if bytes[i] == 0, bytes[i + 1] == 0, bytes[i + 2] == 1 {
            let code = (i > 0 && bytes[i - 1] == 0) ? i - 1 : i
            starts.append((code, i + 3))
            i += 3
        } else {
            i += 1
        }
    }
    var nals: [Data] = []
    for (n, start) in starts.enumerated() {
        let end = n + 1 < starts.count ? starts[n + 1].code : bytes.count
        nals.append(Data(bytes[start.payload..<end]))
    }
    return nals
}

final class RtpH264Tests: XCTestCase {
    private struct Vectors: Decodable {
        struct Packet: Decodable { let hex: String }
        struct Nal: Decodable { let ts: UInt32; let au_end: Bool; let nal: String }
        struct Counters: Decodable {
            let stap_a_dropped: Int
            let fu_a_dropped: Int
            let unsupported_dropped: Int
            let invalid_dropped: Int
        }
        struct Case: Decodable {
            let name: String
            let packets: [Packet]
            let nals: [Nal]
            let counters: Counters
        }
        let cases: [Case]
    }

    func testRtpVectors() throws {
        let vectors = try JSONDecoder().decode(
            Vectors.self, from: MissionFixturesDroneLinks.data("rtp_vectors.json"))
        XCTAssertFalse(vectors.cases.isEmpty)
        for testCase in vectors.cases {
            var depacketizer = RtpH264Depacketizer()
            var out: [RtpNal] = []
            for packet in testCase.packets {
                if let nal = depacketizer.push(hex(packet.hex)) { out.append(nal) }
            }
            let expected = testCase.nals.map {
                RtpNal(nal: hex($0.nal), timestamp: $0.ts, auEnd: $0.au_end)
            }
            XCTAssertEqual(out, expected, testCase.name)
            let c = depacketizer.counters
            XCTAssertEqual(c.stapADropped, testCase.counters.stap_a_dropped, testCase.name)
            XCTAssertEqual(c.fuADropped, testCase.counters.fu_a_dropped, testCase.name)
            XCTAssertEqual(c.unsupportedDropped, testCase.counters.unsupported_dropped, testCase.name)
            XCTAssertEqual(c.invalidDropped, testCase.counters.invalid_dropped, testCase.name)
        }
    }

    func testEmptyDatagramIsInvalid() {
        var depacketizer = RtpH264Depacketizer()
        XCTAssertNil(depacketizer.push(Data()))
        XCTAssertEqual(depacketizer.counters.invalidDropped, 1)
    }
}

final class H264DecoderTests: XCTestCase {
    private func clipURL() -> URL {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { url.deleteLastPathComponent() }
        return url.appendingPathComponent("e2e/fixtures/tello_testsrc2.h264")
    }

    func testDecodesTestClipToFullSizeFrames() throws {
        let nals = splitAnnexB(try Data(contentsOf: clipURL()))
        XCTAssertGreaterThan(nals.count, 10)

        let decoder = H264Decoder()
        let lock = NSLock()
        var frames: [DecodedFrame] = []
        decoder.onFrame = { frame in
            lock.lock(); frames.append(frame); lock.unlock()
        }
        for nal in nals { try decoder.decode(nal: nal) }
        decoder.flush()

        lock.lock(); defer { lock.unlock() }
        XCTAssertEqual(decoder.errors, 0)
        // 2 s at 30 fps; allow a short tail the decoder may hold back.
        XCTAssertGreaterThanOrEqual(frames.count, 55)
        for frame in frames {
            XCTAssertEqual(frame.width, 960)
            XCTAssertEqual(frame.height, 720)
            XCTAssertEqual(CVPixelBufferGetPixelFormatType(frame.pixelBuffer), kCVPixelFormatType_32BGRA)
        }
    }

    func testSlicesBeforeFirstIdrAreSkipped() throws {
        let nals = splitAnnexB(try Data(contentsOf: clipURL()))
        let decoder = H264Decoder()
        var count = 0
        decoder.onFrame = { _ in count += 1 }
        // A non-IDR slice with no parameter sets or IDR yet produces nothing and does not throw.
        if let slice = nals.first(where: { $0[0] & 0x1F == 1 }) {
            try decoder.decode(nal: slice)
        }
        decoder.flush()
        XCTAssertEqual(count, 0)
    }
}
