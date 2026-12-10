import Foundation
import XCTest

@testable import VideoFraming

final class HEVCAccessUnitSplitterTests: XCTestCase {
    private let startCode = Data([0, 0, 0, 1])
    private let vps = Data([0x40, 0x01, 0x0C])
    private let sps = Data([0x42, 0x01, 0x01])
    private let pps = Data([0x44, 0x01, 0xC1])
    private let aud = Data([0x46, 0x01, 0x50])
    private let sei = Data([0x4E, 0x01, 0x05])

    /// 切片：`type` 是 NAL 类型，`first` 表示它是这一帧的第一个切片段。
    private func slice(_ type: UInt8, first: Bool, tag: UInt8) -> Data {
        Data([type << 1, 0x01, first ? 0x80 : 0x00, tag])
    }

    private func stream(_ units: [Data]) -> Data {
        var out = Data()
        for unit in units {
            out.append(startCode)
            out.append(unit)
        }
        return out
    }

    func testSplitsAtParameterSetsAUDAndFirstSliceSegments() {
        let idr = slice(19, first: true, tag: 1)
        let p1 = slice(1, first: true, tag: 2)
        let p2a = slice(1, first: true, tag: 3)
        let p2b = slice(1, first: false, tag: 4)  // 同一帧的第二个切片段
        let cra = slice(21, first: true, tag: 5)
        let units = HEVCAccessUnitSplitter.split(
            stream([vps, sps, pps, sei, idr, p1, aud, p2a, p2b, vps, sps, pps, cra]))

        XCTAssertEqual(units.map(\.isKeyframe), [true, false, false, true])
        XCTAssertEqual(units[0].annexB, stream([vps, sps, pps, sei, idr]))
        XCTAssertEqual(units[1].annexB, stream([p1]))
        XCTAssertEqual(units[2].annexB, stream([aud, p2a, p2b]), "不是首个切片段的切片留在同一帧里")
        XCTAssertEqual(units[3].annexB, stream([vps, sps, pps, cra]))
    }

    func testStreamWithoutSlicesYieldsNothing() {
        XCTAssertTrue(HEVCAccessUnitSplitter.split(stream([vps, sps, pps])).isEmpty)
        XCTAssertTrue(HEVCAccessUnitSplitter.split(Data()).isEmpty)
        XCTAssertTrue(HEVCAccessUnitSplitter.split(Data([1, 2, 3, 4])).isEmpty, "没有起始码")
    }
}
