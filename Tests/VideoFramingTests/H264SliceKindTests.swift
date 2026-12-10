import Foundation
import XCTest

@testable import VideoFraming

/// 片头最前面的两个字段读出「这一片是哪一种」（ITU-T H.264 表 7-6）。
final class H264SliceKindTests: XCTestCase {
    /// 把一串比特（"1"、"0"）拼成字节，不足一字节的补 0；`00 00` 后面跟着 ≤ 3 的字节时插入防竞争字节。
    private func nal(header: UInt8, bits: String) -> Data {
        var raw: [UInt8] = []
        var current: UInt8 = 0
        var count = 0
        for bit in bits {
            current = (current << 1) | (bit == "1" ? 1 : 0)
            count += 1
            if count == 8 {
                raw.append(current)
                current = 0
                count = 0
            }
        }
        if count > 0 { raw.append(current << UInt8(8 - count)) }
        var out = Data([header])
        var zeros = 0
        for byte in raw {
            if zeros >= 2, byte <= 3 {
                out.append(3)
                zeros = 0
            }
            out.append(byte)
            zeros = byte == 0 ? zeros + 1 : 0
        }
        return out
    }

    /// 无符号指数哥伦布码。
    private func ue(_ value: Int) -> String {
        let binary = String(value + 1, radix: 2)
        return String(repeating: "0", count: binary.count - 1) + binary
    }

    /// 十种 `slice_type`：0 / 5 是 P，1 / 6 是 B，2 / 7 是 I，3 / 8 是 SP（算作 P），4 / 9 是 SI（算作 I）。
    func testAllTenSliceTypes() {
        let expected: [H264SliceKind] = [
            .predicted, .bidirectional, .intra, .predicted, .intra,
            .predicted, .bidirectional, .intra, .predicted, .intra,
        ]
        for (type, kind) in expected.enumerated() {
            for header: UInt8 in [0x41, 0x01, 0x65, 0x25] {
                let unit = nal(header: header, bits: ue(0) + ue(type) + "1010")
                XCTAssertEqual(H264SliceKind.of(unit), kind, "slice_type \(type)，单元头 \(header)")
            }
        }
    }

    /// 片不是从第 0 个宏块开始的（一帧分成几片时后面的那些片），照样读得出。宏块序号大到编码里连着
    /// 两个 0 字节时，码流里会插防竞争字节，要先去掉。
    func testSlicesThatStartFurtherIntoThePicture() {
        for first in [1, 7, 119, 4998, 70000, 1_000_000, 4_194_303] {
            let unit = nal(header: 0x41, bits: ue(first) + ue(6) + "1")
            XCTAssertEqual(H264SliceKind.of(unit), .bidirectional, "first_mb_in_slice = \(first)")
        }
        // 序号 4194303 的编码以 22 个 0 开头：头两个字节是 00 00，第三个字节是 02，码流里要插一个 03。
        let escaped = nal(header: 0x41, bits: ue(4_194_303) + ue(5))
        XCTAssertTrue(escaped.dropFirst().starts(with: [0, 0, 3]), "这个例子里确实有防竞争字节")
        XCTAssertEqual(H264SliceKind.of(escaped), .predicted)
    }

    /// 不是画面单元的（参数集、增强信息、定界符……）、短到读不出的、`slice_type` 超出 0–9 的：没有。
    func testThingsThatAreNotSlices() {
        for header: UInt8 in [0x67, 0x68, 0x06, 0x09, 0x0C, 0x00, 0x1F] {
            XCTAssertNil(H264SliceKind.of(nal(header: header, bits: ue(0) + ue(1))), "单元头 \(header)")
        }
        XCTAssertNil(H264SliceKind.of(Data()))
        XCTAssertNil(H264SliceKind.of(Data([0x41])))
        XCTAssertNil(H264SliceKind.of(Data([0x41, 0x00])), "指数哥伦布码没写完")
        XCTAssertNil(H264SliceKind.of(nal(header: 0x41, bits: ue(0) + ue(10))))
    }

    func testRandomBytesNeverCrash() {
        var rng = SeededGenerator(seed: 20270115)
        for _ in 0..<5000 {
            let count = Int.random(in: 0...24, using: &rng)
            _ = H264SliceKind.of(Data((0..<count).map { _ in UInt8.random(in: 0...255, using: &rng) }))
        }
    }
}
