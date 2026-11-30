import Foundation
import XCTest
@testable import DroneLinks

final class NalAssemblerTests: XCTestCase {
    private let sc: [UInt8] = [0, 0, 0, 1]

    private func nal(_ body: UInt8...) -> [UInt8] { sc + body }

    func testEmitsAUnitOnlyWhenTheNextStartCodeArrives() {
        var a = NalAssembler()
        XCTAssertTrue(a.push(nal(0x67, 1, 2)).isEmpty)
        let out = a.push(nal(0x68, 3))
        XCTAssertEqual(out, [Data(nal(0x67, 1, 2))])
    }

    func testDropsBytesBeforeTheFirstStartCode() {
        var a = NalAssembler()
        let out = a.push([9, 9, 9] + nal(0x67, 1) + nal(0x68, 2))
        XCTAssertEqual(out, [Data(nal(0x67, 1))])
    }

    func testJoinsAUnitSplitAcrossDatagrams() {
        var a = NalAssembler()
        let whole = nal(0x65, 1, 2, 3, 4, 5, 6) + nal(0x41, 7)
        var out: [Data] = []
        var index = 0
        while index < whole.count {
            out += a.push(Array(whole[index..<min(index + 3, whole.count)]))
            index += 3
        }
        XCTAssertEqual(out, [Data(nal(0x65, 1, 2, 3, 4, 5, 6))])
    }

    func testFindsAStartCodeSplitAcrossTwoDatagrams() {
        var a = NalAssembler()
        XCTAssertTrue(a.push(nal(0x67, 1) + [0, 0]).isEmpty)
        XCTAssertEqual(a.push([0, 1, 0x68, 2]), [Data(nal(0x67, 1))])
    }

    func testEmitsSeveralUnitsFromOneDatagram() {
        var a = NalAssembler()
        let out = a.push(nal(1) + nal(2) + nal(3) + nal(4))
        XCTAssertEqual(out.count, 3)
        XCTAssertEqual(out[2], Data(nal(3)))
    }

    func testResetsWhenTheAccumulatorOutgrowsItsLimit() {
        var a = NalAssembler(maxBytes: 64)
        _ = a.push(nal(UInt8(5)) + [UInt8](repeating: 5, count: 80))
        XCTAssertTrue(a.push([1]).isEmpty)
        XCTAssertEqual(a.overflowResets, 1)
        XCTAssertEqual(a.push(nal(7) + nal(8)), [Data(nal(7))])
    }

    func testAcceptsData() {
        var a = NalAssembler()
        let out = a.push(Data(nal(1) + nal(2)))
        XCTAssertEqual(out, [Data(nal(1))])
    }
}
