import CastLinkCore
import Foundation
import XCTest

@testable import BinaryPlist

/// 测试向量由 Python `plistlib.dumps(obj, fmt=FMT_BINARY)` 生成（权威参考实现），
/// 以十六进制内嵌，严格校验我们的解析器与 Apple 格式一致。
final class BinaryPlistTests: XCTestCase {

    private func bytes(_ hex: String) -> Data {
        var data = Data()
        var i = hex.startIndex
        while i < hex.endIndex {
            let j = hex.index(i, offsetBy: 2)
            data.append(UInt8(hex[i..<j], radix: 16)!)
            i = j
        }
        return data
    }

    private func parse(_ hex: String) throws -> BinaryPlist.Value {
        try BinaryPlist.parse(bytes(hex))
    }

    func testScalars() throws {
        XCTAssertEqual(
            try parse(
                "62706c697374303009080000000000000101000000000000000100000000000000000000000000000009"),
            .bool(true))
        XCTAssertEqual(
            try parse(
                "62706c697374303008080000000000000101000000000000000100000000000000000000000000000009"),
            .bool(false))
        XCTAssertEqual(
            try parse(
                "62706c6973743030100508000000000000010100000000000000010000000000000000000000000000000a"),
            .integer(5))
        XCTAssertEqual(
            try parse(
                "62706c697374303011012c08000000000000010100000000000000010000000000000000000000000000000b"
            ), .integer(300))
        XCTAssertEqual(
            try parse(
                "62706c6973743030120001117008000000000000010100000000000000010000000000000000000000000000000d"
            ), .integer(70000))
        XCTAssertEqual(
            try parse(
                "62706c697374303013000000012a05f200080000000000000101000000000000000100000000000000000000000000000011"
            ), .integer(5_000_000_000))
        XCTAssertEqual(
            try parse(
                "62706c697374303013ffffffffffffffff080000000000000101000000000000000100000000000000000000000000000011"
            ), .integer(-1))
        XCTAssertEqual(
            try parse(
                "62706c6973743030233ff8000000000000080000000000000101000000000000000100000000000000000000000000000011"
            ), .real(1.5))
    }

    func testStringsAndData() throws {
        XCTAssertEqual(
            try parse(
                "62706c697374303057436172506c6179080000000000000101000000000000000100000000000000000000000000000010"
            ), .string("CarPlay"))
        XCTAssertEqual(
            try parse(
                "62706c6973743030628f66673a08000000000000010100000000000000010000000000000000000000000000000d"
            ), .string("车机"))
        XCTAssertEqual(
            try parse(
                "62706c6973743030430102ff08000000000000010100000000000000010000000000000000000000000000000c"
            ), .data(Data([0x01, 0x02, 0xFF])))
    }

    func testArrays() throws {
        XCTAssertEqual(
            try parse(
                "62706c6973743030a0080000000000000101000000000000000100000000000000000000000000000009"),
            .array([]))
        XCTAssertEqual(
            try parse(
                "62706c6973743030a30102031001517809080c0e100000000000000101000000000000000400000000000000000000000000000011"
            ),
            .array([.integer(1), .string("x"), .bool(true)]))
    }

    func testDictAndNested() throws {
        let dict = try parse(
            "62706c6973743030d201020304516151621001a2050610021003080d0f11131618000000000000010100000000000000070000000000000000000000000000001a"
        )
        XCTAssertEqual(dict, .dict(["a": .integer(1), "b": .array([.integer(2), .integer(3)])]))

        let nested = try parse(
            "62706c6973743030d10102516bd1030455696e6e6572a20506095464656570080b0d1016191a000000000000010100000000000000070000000000000000000000000000001f"
        )
        XCTAssertEqual(
            nested, .dict(["k": .dict(["inner": .array([.bool(true), .string("deep")])])]))
    }

    func testDateBigArrayEmpties() throws {
        XCTAssertEqual(
            try parse(
                "62706c6973743030333ff0000000000000080000000000000101000000000000000100000000000000000000000000000011"
            ), .date(1.0))
        // 20 元素数组用 0xF 大小编码（0xAF 10 14 …）。
        let big = try parse(
            "62706c6973743030af10140102030405060708090a0b0c0d0e0f10111213141000100110021003100410051006100710081009100a100b100c100d100e100f1010101110121013081f21232527292b2d2f31333537393b3d3f4143450000000000000101000000000000001500000000000000000000000000000047"
        )
        guard case .array(let items) = big else { return XCTFail("应为数组") }
        XCTAssertEqual(items.count, 20)
        XCTAssertEqual(items[19], .integer(19))

        XCTAssertEqual(
            try parse(
                "62706c697374303050080000000000000101000000000000000100000000000000000000000000000009"),
            .string(""))
        XCTAssertEqual(
            try parse(
                "62706c697374303040080000000000000101000000000000000100000000000000000000000000000009"),
            .data(Data()))
    }

    func testHandBuiltUidSetFloatNull() throws {
        // 以下向量由脚本按 bplist00 规范精确构造（uid/set/null 非 plistlib 可直接产出）。
        XCTAssertEqual(
            try parse(
                "62706c6973743030800508000000000000010100000000000000010000000000000000000000000000000a"
            ), .uid(5))
        // 4 字节 real 1.5
        XCTAssertEqual(
            try parse(
                "62706c6973743030223fc0000008000000000000010100000000000000010000000000000000000000000000000d"
            ), .real(1.5))
        // set（0xC0）含一个 true，当作数组解析
        XCTAssertEqual(
            try parse(
                "62706c6973743030c10109080a000000000000010100000000000000020000000000000000000000000000000b"
            ), .array([.bool(true)]))
        // null（0x00）
        XCTAssertEqual(
            try parse(
                "62706c697374303000080000000000000101000000000000000100000000000000000000000000000009"),
            .null)
    }

    /// Python `plistlib` 写的四条向量：同样的 64 位，当无符号数写是 16 字节的整数，当负数写是 8 字节的。
    /// `{"streamConnectionID": 2**63 + 5}`、`{"streamConnectionID": 2**64 - 1, "type": 110}`、
    /// `{"streamConnectionID": -(2**63) + 5}`、`{"streamConnectionID": -1, "type": 110}`。
    private static let justOverUnsigned =
        "62706c6973743030d101025f101273747265616d436f6e6e656374696f6e4944"
        + "1400000000000000008000000000000005"
        + "080b200000000000000101000000000000000300000000000000000000000000000031"
    private static let allOnesUnsigned =
        "62706c6973743030d2010203045f101273747265616d436f6e6e656374696f6e49445474797065"
        + "140000000000000000ffffffffffffffff106e"
        + "080d222738000000000000010100000000000000050000000000000000000000000000003a"
    private static let justOverSigned =
        "62706c6973743030d101025f101273747265616d436f6e6e656374696f6e4944"
        + "138000000000000005"
        + "080b200000000000000101000000000000000300000000000000000000000000000029"
    private static let allOnesSigned =
        "62706c6973743030d2010203045f101273747265616d436f6e6e656374696f6e49445474797065"
        + "13ffffffffffffffff106e"
        + "080d2227300000000000000101000000000000000500000000000000000000000000000032"

    /// 放不进有符号 64 位的无符号数，苹果的格式写成 16 字节整数。手机发来的随机 64 位流号可能是这个样子：
    /// 读出来是 `.unsigned`，和写成 8 字节负数来的同样 64 位分得开。
    func testSixteenByteIntegersWrittenForBigUnsignedValuesAreReadAsUnsigned() throws {
        XCTAssertEqual(
            try parse(Self.justOverUnsigned), .dict(["streamConnectionID": .unsigned((1 << 63) + 5)]))
        XCTAssertEqual(
            try parse(Self.allOnesUnsigned),
            .dict(["streamConnectionID": .unsigned(UInt64.max), "type": .integer(110)]))
    }

    /// 同样的 64 位写成 8 字节来的是负数：读出来是 `.integer`，不和上面那种混在一起。
    func testEightByteIntegersWithTheTopBitSetAreReadAsNegative() throws {
        XCTAssertEqual(
            try parse(Self.justOverSigned), .dict(["streamConnectionID": .integer(Int64.min + 5)]))
        XCTAssertEqual(
            try parse(Self.allOnesSigned), .dict(["streamConnectionID": .integer(-1), "type": .integer(110)]))
    }

    /// 读进来的值原样写回去，字节和来的时候一样——两种写法都是。回填手机发来的流号靠的就是这一条。
    func testWhatIsReadIsWrittenBackByteForByte() throws {
        for vector in [Self.justOverUnsigned, Self.allOnesUnsigned, Self.justOverSigned, Self.allOnesSigned] {
            XCTAssertEqual(hex(try BinaryPlist.serialize(try parse(vector))), vector)
        }
    }

    /// 只要那 64 位的用 `bits64`：两种写法给的一样；不是整数的没有。
    func testBits64GivesTheSameSixtyFourBitsForEitherWriting() throws {
        for (unsigned, signed) in [
            (Self.justOverUnsigned, Self.justOverSigned), (Self.allOnesUnsigned, Self.allOnesSigned),
        ] {
            guard case .dict(let one) = try parse(unsigned), case .dict(let other) = try parse(signed) else {
                return XCTFail("不是字典")
            }
            XCTAssertNotEqual(one["streamConnectionID"], other["streamConnectionID"], "是两个数")
            XCTAssertNotNil(one["streamConnectionID"]?.bits64)
            XCTAssertEqual(one["streamConnectionID"]?.bits64, other["streamConnectionID"]?.bits64)
        }
        XCTAssertEqual(BinaryPlist.Value.integer(7).bits64, 7)
        XCTAssertEqual(BinaryPlist.Value.integer(-1).bits64, UInt64.max)
        XCTAssertEqual(BinaryPlist.Value.integer(Int64.min).bits64, 1 << 63)
        XCTAssertEqual(BinaryPlist.Value.unsigned(UInt64.max).bits64, UInt64.max)
        XCTAssertEqual(BinaryPlist.Value.unsigned(3).bits64, 3)
        for other: BinaryPlist.Value in [
            .null, .bool(true), .real(7), .string("7"), .data(Data([7])), .date(7), .uid(7),
            .array([.integer(7)]),
            .dict(["n": .integer(7)]),
        ] {
            XCTAssertNil(other.bits64, "\(other)")
        }
    }

    /// 写的方向：`.unsigned` 里不小于 2^63 的数写成 16 字节整数，同样的 64 位放在 `.integer` 里写成 8 字节的负数；
    /// 写出来和 Python `plistlib` 的逐字节相同（就是上面那四条向量）。
    func testBothWritingsComeOutLikeTheReferenceWriter() throws {
        XCTAssertEqual(
            hex(try BinaryPlist.serialize(.dict(["streamConnectionID": .unsigned((1 << 63) + 5)]))),
            Self.justOverUnsigned)
        XCTAssertEqual(
            hex(
                try BinaryPlist.serialize(
                    .dict(["streamConnectionID": .unsigned(UInt64.max), "type": .integer(110)]))),
            Self.allOnesUnsigned)
        XCTAssertEqual(
            hex(try BinaryPlist.serialize(.dict(["streamConnectionID": .integer(Int64.min + 5)]))),
            Self.justOverSigned)
        XCTAssertEqual(
            hex(
                try BinaryPlist.serialize(.dict(["streamConnectionID": .integer(-1), "type": .integer(110)]))),
            Self.allOnesSigned)
    }

    /// 自己装无符号数用 `uint64(_:)`：放得进有符号 64 位的是普通整数，放不进的是 `.unsigned`；分界就在 2^63。
    /// 这样装出来的值和读回来的相等。
    func testUInt64PicksTheKindThatReadsBackEqual() throws {
        XCTAssertEqual(BinaryPlist.Value.uint64(0), .integer(0))
        XCTAssertEqual(BinaryPlist.Value.uint64(12345), .integer(12345))
        XCTAssertEqual(BinaryPlist.Value.uint64(UInt64(Int64.max)), .integer(Int64.max))
        XCTAssertEqual(BinaryPlist.Value.uint64(1 << 63), .unsigned(1 << 63))
        XCTAssertEqual(BinaryPlist.Value.uint64(UInt64.max), .unsigned(UInt64.max))
        for value: UInt64 in [0, 7, UInt64(Int64.max), 1 << 63, 0xECD1_2345_0000_0002, UInt64.max] {
            let made = BinaryPlist.Value.uint64(value)
            XCTAssertEqual(try BinaryPlist.parse(try BinaryPlist.serialize(made)), made, "\(value)")
            XCTAssertEqual(made.bits64, value)
        }
    }

    /// `.unsigned` 里放得进有符号 64 位的数，写出来和 `.integer` 一字不差（最短的那种宽度）；分界就在 2^63。
    func testSmallUnsignedValuesAreWrittenExactlyLikeIntegers() throws {
        for value: UInt64 in [0, 9, 255, 256, 65_535, 65_536, 0xFFFF_FFFF, 0x1_0000_0000, UInt64(Int64.max)] {
            XCTAssertEqual(
                try BinaryPlist.serialize(.unsigned(value)),
                try BinaryPlist.serialize(.integer(Int64(value))), "\(value)")
        }
        let last8 = try BinaryPlist.serialize(.unsigned(UInt64(Int64.max)))
        XCTAssertEqual(hex(last8.dropFirst(8).prefix(9)), "137fffffffffffffff", "2^63 − 1 还是 8 字节")
        let first16 = try BinaryPlist.serialize(.unsigned(1 << 63))
        XCTAssertEqual(
            hex(first16.dropFirst(8).prefix(17)), "1400000000000000008000000000000000", "2^63 起是 16 字节")
        // 同一个位型按 `.integer` 写是 8 字节的负数——这就是两种写法的差别。
        let negative = try BinaryPlist.serialize(.integer(Int64(bitPattern: 1 << 63)))
        XCTAssertEqual(hex(negative.dropFirst(8).prefix(9)), "138000000000000000")
    }

    /// 写出去再读回来：不小于 2^63 的无符号数还是 `.unsigned`、值不变；小的读回来是普通整数（写出来本来就一样）；
    /// 负数还是那个负数。
    func testWhatIsWrittenReadsBackAsTheSameNumber() throws {
        for value: UInt64 in [1 << 63, (1 << 63) + 5, 0xC0DE_0000_0000_0065, UInt64.max] {
            let back = try BinaryPlist.parse(try BinaryPlist.serialize(.dict(["id": .unsigned(value)])))
            XCTAssertEqual(back, .dict(["id": .unsigned(value)]), "\(value)")
        }
        for value: UInt64 in [0, 7, 0xFFFF_FFFF, UInt64(Int64.max)] {
            let back = try BinaryPlist.parse(try BinaryPlist.serialize(.dict(["id": .unsigned(value)])))
            XCTAssertEqual(back, .dict(["id": .integer(Int64(value))]), "\(value)")
        }
        for value: Int64 in [-1, -2, Int64.min, Int64.min + 5, Int64(bitPattern: 0xC0DE_0000_0000_0065)] {
            let back = try BinaryPlist.parse(try BinaryPlist.serialize(.dict(["id": .integer(value)])))
            XCTAssertEqual(back, .dict(["id": .integer(value)]), "\(value)")
        }
    }

    private func hex<Bytes: Sequence>(_ bytes: Bytes) -> String where Bytes.Element == UInt8 {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// 单个 16 字节整数的 plist：`bplist00` + 0x14 + 高 8 字节 + 低 8 字节 + 偏移表 + 尾部。
    private func sixteenByteInteger(high: String, low: String) -> String {
        "62706c6973743030" + "14" + high + low + "08" + "000000000000" + "0101"
            + "0000000000000001" + "0000000000000000" + "0000000000000019"
    }

    func testSixteenByteIntegersThatFitIn64BitsKeepTheirValue() throws {
        XCTAssertEqual(
            try parse(sixteenByteInteger(high: "0000000000000000", low: "000000000000002a")),
            .integer(42))
        XCTAssertEqual(
            try parse(sixteenByteInteger(high: "ffffffffffffffff", low: "fffffffffffffffe")),
            .integer(-2), "负数写成 16 字节时高 8 字节全 1")
        XCTAssertEqual(
            try parse(sixteenByteInteger(high: "ffffffffffffffff", low: "8000000000000000")),
            .integer(Int64.min))
    }

    func testSixteenByteIntegersBeyond64BitsAreRefused() {
        // 真的超过 64 位：2^64。
        XCTAssertThrowsError(
            try parse(sixteenByteInteger(high: "0000000000000001", low: "0000000000000000")))
        // 比 Int64.min 还小：高 8 字节全 1，但低 8 字节的最高位是 0。
        XCTAssertThrowsError(
            try parse(sixteenByteInteger(high: "ffffffffffffffff", low: "7fffffffffffffff")))
        // 高 8 字节既不是全 0 也不是全 1。
        XCTAssertThrowsError(
            try parse(sixteenByteInteger(high: "00000000ffffffff", low: "0000000000000001")))
        // 32 字节整数照旧不收。
        XCTAssertThrowsError(
            try parse(
                "62706c6973743030" + "15" + String(repeating: "00", count: 32) + "08"
                    + "000000000000" + "0101" + "0000000000000001" + "0000000000000000"
                    + "0000000000000029"))
    }

    func testRejectsNonStringKey() {
        // 字典键是整型 → 抛错。
        XCTAssertThrowsError(
            try parse(
                "62706c6973743030d10102100109080b0d000000000000010100000000000000030000000000000000000000000000000e"
            ))
    }

    func testRejectsBadReferencesAndSizes() {
        // 数组引用越界（ref=5，仅 1 个对象）。
        XCTAssertThrowsError(
            try parse(
                "62706c6973743030a10508000000000000010100000000000000010000000000000000000000000000000a"))
        // 0xF 大小标记后不是 int（0x4F 0x53）。
        XCTAssertThrowsError(
            try parse(
                "62706c69737430304f5308000000000000010100000000000000010000000000000000000000000000000a"))
        // 偏移表项越界（指向 255）。
        XCTAssertThrowsError(
            try parse(
                "62706c697374303009ff0000000000000101000000000000000100000000000000000000000000000009"))
    }

    func testRejectsMalformed() {
        XCTAssertThrowsError(try BinaryPlist.parse(Data()))  // 空
        XCTAssertThrowsError(try BinaryPlist.parse(Data("bplist00".utf8)))  // 无 trailer
        XCTAssertThrowsError(try BinaryPlist.parse(Data(count: 40)))  // 魔数错
        // 魔数对但 trailer 字段非法（offsetSize=0）。
        var bad = Data("bplist00".utf8) + Data(count: 32)
        bad[8] = 0x08  // 一个 false 对象
        XCTAssertThrowsError(try BinaryPlist.parse(bad))
        // 未知简单值（0x0F fill）与未知对象类型（0x70）。
        XCTAssertThrowsError(
            try parse(
                "62706c6973743030"  // bplist00
                    + "0f"  // object 0: 0x0F 未知简单值
                    + "08"  // offset table: obj0 @ 8
                    + "000000000000" + "0101"  // pad+sortV, offsetSize=1, refSize=1
                    + "0000000000000001" + "0000000000000000" + "0000000000000009"))
        XCTAssertThrowsError(
            try parse(
                "62706c6973743030" + "70" + "08" + "000000000000" + "0101"
                    + "0000000000000001" + "0000000000000000" + "0000000000000009"))
    }

    func testSerializeRoundTrip() throws {
        let values: [BinaryPlist.Value] = [
            .bool(true), .bool(false), .null,
            .integer(5), .integer(300), .integer(70000), .integer(5_000_000_000), .integer(-1),
            .real(1.5), .real(-3.25),
            .string("CarPlay"), .string("车机"), .string(""),
            .data(Data([0x01, 0x02, 0xFF])), .data(Data()),
            .uid(7), .date(1.0),
            .array([]), .array([.integer(1), .string("x"), .bool(true)]),
            .dict(["a": .integer(1), "b": .array([.integer(2), .integer(3)])]),
            .dict(["k": .dict(["inner": .array([.bool(true), .string("deep")])])]),
            // 重复值：确保引用按位置、不被误合并。
            .array([.integer(1), .integer(1), .string("x"), .string("x")]),
        ]
        for value in values {
            let encoded = try BinaryPlist.serialize(value)
            XCTAssertEqual(try BinaryPlist.parse(encoded), value, "往返失败：\(value)")
        }
    }

    func testSerializeBigCollection() throws {
        let big = BinaryPlist.Value.array((0..<20).map { .integer(Int64($0)) })
        XCTAssertEqual(try BinaryPlist.parse(try BinaryPlist.serialize(big)), big)
    }

    /// 尾部里的两个宽度过得了系统的读法开读之前的检查：它要求编号的宽度放得下的数比对象个数**多**、偏移的宽度
    /// 放得下的数比偏移表的位置**多**，不满足的整份不认（依据是苹果公开的那份实现）。正好 256 个对象、编号写
    /// 1 个字节的那种，自己读得回来、手机不认——原先按最大的编号挑宽度，写的就是这种。
    func testTheTwoWidthsInTheTrailerPassTheSystemReadersChecks() throws {
        func trailer(_ encoded: Data) -> (offsetSize: Int, refSize: Int, objects: Int, table: Int) {
            let tail = [UInt8](encoded.suffix(32))
            func number(_ range: Range<Int>) -> Int { tail[range].reduce(0) { $0 << 8 | Int($1) } }
            return (Int(tail[6]), Int(tail[7]), number(8..<16), number(24..<32))
        }
        // 数组自己算一个对象：n 个元素是 n + 1 个对象。
        let edges = [(254, 1), (255, 2), (256, 2), (65534, 2), (65535, 4), (65536, 4)]
        for (elements, width) in edges {
            let value = BinaryPlist.Value.array((0..<elements).map { .integer(Int64($0 % 7)) })
            let encoded = try BinaryPlist.serialize(value)
            let found = trailer(encoded)
            XCTAssertEqual(found.objects, elements + 1)
            XCTAssertEqual(found.refSize, width, "\(found.objects) 个对象")
            if elements < 300 { XCTAssertEqual(try BinaryPlist.parse(encoded), value) }
        }
        // 偏移表正好落在 255、256、257 和 65535、65536、65537：一块字节，前面是 8 字节的头和它自己的头
        // （3 或 4 字节）。
        let tables = [
            (244, 255, 1), (245, 256, 2), (246, 257, 2),
            (65523, 65535, 2), (65524, 65536, 4), (65525, 65537, 4),
        ]
        for (count, table, width) in tables {
            let found = trailer(try BinaryPlist.serialize(.data(Data(count: count))))
            XCTAssertEqual(found.table, table)
            XCTAssertEqual(found.offsetSize, width, "偏移表在 \(table)")
        }
        // 一路扫过去：每一种个数，两条检查都过。
        for elements in 0..<600 {
            let value = BinaryPlist.Value.array((0..<elements).map { .integer(Int64($0)) })
            let found = trailer(try BinaryPlist.serialize(value))
            XCTAssertGreaterThan(1 << (8 * found.refSize), found.objects, "\(elements) 个元素：编号的宽度")
            XCTAssertGreaterThan(1 << (8 * found.offsetSize), found.table, "\(elements) 个元素：偏移的宽度")
        }
    }

    func testSerializeWideAndLongValues() throws {
        let values: [BinaryPlist.Value] = [
            .string(String(repeating: "A", count: 300)),  // >255 ASCII → 0x5F + int 大小
            .string(String(repeating: "车", count: 200)),  // UTF-16 序列化路径
            .data(Data(repeating: 0xAB, count: 400)),  // >255 data → 0x4F + int 大小
            .uid(0xABCD),  // 多字节 uid
            .uid(0x11223344),  // 4 字节 uid
            .dict(
                [String: BinaryPlist.Value](
                    uniqueKeysWithValues: (0..<30).map { ("k\($0)", .integer(Int64($0))) })),  // >15 项字典
        ]
        for value in values {
            XCTAssertEqual(try BinaryPlist.parse(try BinaryPlist.serialize(value)), value)
        }
    }

    func testFuzzNeverCrashes() {
        var rng = SeededGenerator()
        let prefix = Data("bplist00".utf8)
        for _ in 0..<4000 {
            let n = Int.random(in: 0...80, using: &rng)
            let body = Data((0..<n).map { _ in UInt8.random(in: 0...255, using: &rng) })
            _ = try? BinaryPlist.parse(prefix + body)
            _ = try? BinaryPlist.parse(body)
        }
    }
}
