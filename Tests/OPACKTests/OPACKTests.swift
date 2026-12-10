import CastLinkCore
import Foundation
import XCTest

@testable import OPACK

/// 测试向量由 pyatv 的 OPACK 参考实现生成（pyatv.support.opack），逐字节对齐，含去重回引。
final class OPACKTests: XCTestCase {

    private func hex(_ s: String) -> Data {
        var d = Data()
        var i = s.startIndex
        while i < s.endIndex {
            let j = s.index(i, offsetBy: 2)
            d.append(UInt8(s[i..<j], radix: 16)!)
            i = j
        }
        return d
    }

    /// (值, pyatv 期望十六进制)。
    private func cases() -> [(OPACK.Value, String)] {
        [
            (.null, "04"),
            (.bool(true), "01"),
            (.bool(false), "02"),
            (.integer(0), "08"),
            (.integer(1), "09"),
            (.integer(39), "2f"),
            (.integer(40), "3028"),
            (.integer(255), "30ff"),
            (.integer(256), "310001"),
            (.integer(70000), "3270110100"),
            (.integer(5_000_000_000), "3300f2052a01000000"),
            (.double(1.5), "36000000000000f83f"),
            (.string("CarPlay"), "47436172506c6179"),
            (.string("车机"), "46e8bda6e69cba"),
            (.string(""), "40"),
            (.string(String(repeating: "A", count: 33)), "6121" + String(repeating: "41", count: 33)),
            (.data(Data([0x01, 0x02, 0xFF])), "730102ff"),
            (.data(Data()), "70"),
            (.data(Data(repeating: 0xAB, count: 33)), "9121" + String(repeating: "ab", count: 33)),
            (.array([.integer(1), .string("x"), .bool(true)]), "d309417801"),
            (.array([]), "d0"),
            (.array((0..<16).map { .integer(Int64($0)) }), "df08090a0b0c0d0e0f101112131415161703"),
            (
                .dict([
                    OPACK.Entry(.string("a"), .integer(1)),
                    OPACK.Entry(.string("b"), .array([.integer(2), .integer(3)])),
                ]), "e24161094162d20a0b"
            ),
            (.dict([]), "e0"),
            (
                .dict((0..<16).map { OPACK.Entry(.string(String($0)), .integer(Int64($0))) }),
                "ef41300841310941320a41330b41340c41350d41360e41370f41381041391142313012423131134231321442313315423134164231351703"
            ),
            (
                .array([.string("hello"), .string("hello"), .string("hello")]),
                "d34568656c6c6fa0a0"
            ),
            (
                .dict([
                    OPACK.Entry(.string("k1"), .string("same")),
                    OPACK.Entry(.string("k2"), .string("same")),
                ]), "e2426b314473616d65426b32a1"
            ),
        ]
    }

    func testPackMatchesPyatv() {
        for (value, expected) in cases() {
            XCTAssertEqual(
                OPACK.pack(value).map { String(format: "%02x", $0) }.joined(), expected,
                "pack 不匹配：\(value)")
        }
    }

    func testUnpackMatchesPyatv() throws {
        for (value, expected) in cases() {
            XCTAssertEqual(try OPACK.unpack(hex(expected)), value, "unpack 不匹配：\(expected)")
        }
    }

    func testRoundTrip() throws {
        for (value, _) in cases() {
            XCTAssertEqual(try OPACK.unpack(OPACK.pack(value)), value)
        }
    }

    func testFloat32Unpack() throws {
        // 0x35 + 小端 float32（1.5 = 0x3fc00000）。pyatv 只在解包支持 float32。
        XCTAssertEqual(try OPACK.unpack(hex("350000c03f")), .double(1.5))
    }

    func testRejectsMalformed() {
        XCTAssertThrowsError(try OPACK.unpack(Data()))  // 空
        XCTAssertThrowsError(try OPACK.unpack(hex("ff")))  // 未知标记
        XCTAssertThrowsError(try OPACK.unpack(hex("47436172")))  // 字符串长度不足
        XCTAssertThrowsError(try OPACK.unpack(hex("a0")))  // 回引越界（无对象）
        XCTAssertThrowsError(try OPACK.unpack(hex("df08")))  // 无尽数组未终止
    }

    func testLargeStringsAndDataRoundTrip() throws {
        let values: [OPACK.Value] = [
            .string(String(repeating: "A", count: 300)),  // 0x62（>255）
            .string(String(repeating: "B", count: 70000)),  // 0x63（>0xFFFF）
            .data(Data(repeating: 0xCD, count: 300)),  // 0x92
            .data(Data(repeating: 0xEF, count: 70000)),  // 0x93
        ]
        for value in values { XCTAssertEqual(try OPACK.unpack(OPACK.pack(value)), value) }
    }

    func testHighIndexBackReference() throws {
        // 34 个不同字符串后重复第 34 个 → 回引索引 33(0x21) 走 0xC1 分支。
        var items: [OPACK.Value] = (0..<34).map { .string("s\($0)") }
        items.append(.string("s33"))
        let value = OPACK.Value.array(items)
        let packed = OPACK.pack(value)
        // 结尾：0xC1 0x21（index 33 的回引）+ 0x03（无尽数组终止符）。
        XCTAssertEqual(Array(packed.suffix(3)), [0xC1, 0x21, 0x03])
        XCTAssertEqual(try OPACK.unpack(packed), value)
    }

    func testVeryHighIndexBackReference() throws {
        // 257 个不同字符串后重复第 257 个 → 回引索引 256 走 0xC2（2 字节索引）分支。
        var items: [OPACK.Value] = (0..<257).map { .string("v\($0)") }
        items.append(.string("v256"))
        let value = OPACK.Value.array(items)
        let packed = OPACK.pack(value)
        // 0xC2 + 小端 2 字节 index=256(0x0100) + 0x03 终止符。
        XCTAssertEqual(Array(packed.suffix(4)), [0xC2, 0x00, 0x01, 0x03])
        XCTAssertEqual(try OPACK.unpack(packed), value)
    }

    func testRejectsHighIndexOutOfRange() {
        XCTAssertThrowsError(try OPACK.unpack(hex("c121")))  // 0xC1 index 33，但无对象
    }

    /// 0xC1–0xC4 后面的索引占 1 / 2 / 3 / 4 个字节——低四位就是字节数（pyatv 的格式说明；它读的一侧也是这样）。
    func testBackReferencesTakeAsManyIndexBytesAsTheLowNibbleSays() throws {
        // 数组 ["aa", 回引(0), 1]：回引分别用 3 字节的 0xC3 和 4 字节的 0xC4，后面跟一个整数，看读完之后停在哪。
        let expected = OPACK.Value.array([.string("aa"), .string("aa"), .integer(1)])
        XCTAssertEqual(try OPACK.unpack(hex("d3426161c100" + "09")), expected)
        XCTAssertEqual(try OPACK.unpack(hex("d3426161c20000" + "09")), expected)
        XCTAssertEqual(try OPACK.unpack(hex("d3426161c3000000" + "09")), expected)
        XCTAssertEqual(try OPACK.unpack(hex("d3426161c400000000" + "09")), expected)
        // 索引指到表外：报越界。4 个字节全是 1 也只是一个很大的数，不会溢出。
        XCTAssertThrowsError(try OPACK.unpack(hex("d2426161c4ffffffff")))
        XCTAssertThrowsError(try OPACK.unpack(hex("d2426161c3010000")))
        // 索引的字节没给全：报截断。
        XCTAssertThrowsError(try OPACK.unpack(hex("d2426161c30000")))
        XCTAssertThrowsError(try OPACK.unpack(hex("d2426161c4000000")))
    }

    /// 写的一侧和读的一侧用同一种宽度：每一档的两头各核一个。4 个字节装不下的索引不回引。
    func testBackReferencesAreWrittenWithTheWidthTheyAreReadWith() {
        XCTAssertEqual(OPACK.backReference(to: 0), hex("a0"))
        XCTAssertEqual(OPACK.backReference(to: 0x20), hex("c0"))
        XCTAssertEqual(OPACK.backReference(to: 0x21), hex("c121"))
        XCTAssertEqual(OPACK.backReference(to: 0xFF), hex("c1ff"))
        XCTAssertEqual(OPACK.backReference(to: 0x100), hex("c20001"))
        XCTAssertEqual(OPACK.backReference(to: 0xFFFF), hex("c2ffff"))
        XCTAssertEqual(OPACK.backReference(to: 0x1_0000), hex("c3000001"))
        XCTAssertEqual(OPACK.backReference(to: 0xFF_FFFF), hex("c3ffffff"))
        XCTAssertEqual(OPACK.backReference(to: 0x100_0000), hex("c400000001"))
        XCTAssertEqual(OPACK.backReference(to: 0xFFFF_FFFF), hex("c4ffffffff"))
        XCTAssertNil(OPACK.backReference(to: 0x1_0000_0000))
    }

    /// −1 有自己的一个字节 0x07（格式说明的表里就是这么写的）；别的负数走 0x33 八字节补码，
    /// 不会落进单字节那一段、编成非法标记或结束符 0x03。
    func testNegativeIntegersRoundTrip() throws {
        XCTAssertEqual(OPACK.pack(.integer(-1)), hex("07"))
        XCTAssertEqual(try OPACK.unpack(hex("07")), .integer(-1))
        let negatives: [Int64] = [-2, -5, -8, -128, -65536, Int64.min]
        for value in negatives {
            let packed = OPACK.pack(.integer(value))
            XCTAssertEqual(packed.first, 0x33, "负数应走 0x33 八字节补码：\(value)")
            XCTAssertEqual(packed.count, 9, "\(value)")
            XCTAssertEqual(try OPACK.unpack(packed), .integer(value), "\(value)")
        }
        // 负整数在无尽数组中绝不能误编为结束符 0x03。
        let array = OPACK.Value.array((0..<16).map { .integer(-Int64($0) - 1) })
        XCTAssertEqual(try OPACK.unpack(OPACK.pack(array)), array)
    }

    /// 无尽数组借单字节回引超过 maxDecodedNodes 上限时报错而非无限放大。
    func testRejectsBackReferenceNodeAmplification() {
        var bomb = Data([0xDF, 0x42, 0x61, 0x61])
        bomb.append(contentsOf: repeatElement(0xA0, count: OPACK.maxDecodedNodes))
        bomb.append(0x03)
        XCTAssertThrowsError(try OPACK.unpack(bomb)) { error in
            guard case ProtocolError.limitExceeded = error else {
                return XCTFail("应报 limitExceeded，实际：\(error)")
            }
        }
    }

    func testFuzzNeverCrashes() {
        var rng = SeededGenerator()
        for _ in 0..<4000 {
            let n = Int.random(in: 0...48, using: &rng)
            let data = Data((0..<n).map { _ in UInt8.random(in: 0...255, using: &rng) })
            _ = try? OPACK.unpack(data)
        }
    }
}
