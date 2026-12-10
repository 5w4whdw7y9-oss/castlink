import Foundation
import XCTest

@testable import VideoFraming

/// `AnnexB.units` 的起始码扫描做过提速（跳着看字节）。这里用最朴素的逐字节实现对拍，保证结果一字不差。
final class AnnexBScanEquivalenceTests: XCTestCase {
    /// 参照实现：逐字节找 `00 00 01` / `00 00 00 01`，与提速前的写法一致。
    private func referenceUnits(_ data: [UInt8]) -> [[UInt8]]? {
        func next(_ from: Int) -> (code: Int, content: Int)? {
            var i = from
            while i + 3 <= data.count {
                if data[i] == 0, data[i + 1] == 0 {
                    if data[i + 2] == 1 { return (i, i + 3) }
                    if i + 4 <= data.count, data[i + 2] == 0, data[i + 3] == 1 { return (i, i + 4) }
                }
                i += 1
            }
            return nil
        }
        guard let first = next(0) else { return data.isEmpty ? [] : nil }
        var units: [[UInt8]] = []
        var i = first.content
        while i < data.count {
            let following = next(i)
            let end = following?.code ?? data.count
            guard end > i else { return nil }  // 空 NAL：生产实现抛错
            units.append(Array(data[i..<end]))
            guard let following else { break }
            i = following.content
        }
        return units
    }

    func testFastScanMatchesByteByByteScanOnRandomData() {
        let seed = SeededGenerator.seedForThisRun
        var rng = SeededGenerator(seed: seed)
        for round in 0..<30_000 {
            let length = Int.random(in: 0...96, using: &rng)
            // 0 和 1 给足权重，才凑得出各种起始码与「差一点是起始码」的形状。
            let bytes = (0..<length).map { _ -> UInt8 in
                switch Int.random(in: 0..<10, using: &rng) {
                case 0..<5: return 0
                case 5..<8: return 1
                default: return UInt8.random(in: 2...255, using: &rng)
                }
            }
            let expected = referenceUnits(bytes)
            // 一半的轮次用「起点不为 0 的切片」喂进去：下标换算错了这里就会暴露。
            let data: Data
            if round % 2 == 0 {
                data = Data(bytes)
            } else {
                data = (Data([0xEE, 0xEE, 0xEE]) + Data(bytes)).dropFirst(3)
            }
            let actual = (try? AnnexB.units(in: data))?.map { [UInt8]($0) }
            XCTAssertEqual(actual, expected, "种子 \(seed) 第 \(round) 份：\(SeededGenerator.hex(bytes))")
            if actual != expected { return }
        }
    }

    func testStartCodeShapes() throws {
        XCTAssertEqual(try AnnexB.units(in: Data([0, 0, 1, 0x65, 0x88])), [Data([0x65, 0x88])])
        XCTAssertEqual(try AnnexB.units(in: Data([0, 0, 0, 1, 0x65, 0x88])), [Data([0x65, 0x88])])
        // 两个起始码紧挨着数据；最后一个 NAL 一直到末尾。
        XCTAssertEqual(
            try AnnexB.units(in: Data([0, 0, 1, 0x67, 0x42, 0, 0, 0, 1, 0x68, 0, 0, 1, 0x65])),
            [Data([0x67, 0x42]), Data([0x68]), Data([0x65])])
        // 01 前面只有一个 0：不是起始码。
        XCTAssertThrowsError(try AnnexB.units(in: Data([0x41, 0, 1, 0x65])))
    }
}
