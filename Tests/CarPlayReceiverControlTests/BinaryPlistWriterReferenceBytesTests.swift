import BinaryPlist
import Foundation
import XCTest

@testable import CarPlayReceiverControl

/// 我们写给手机的二进制 plist，和另一份独立写的逐字节比。
///
/// 写的一侧原先只有两样保证：自己写、自己读回来相等；四条整数向量和 Python 的 plistlib 字节相同。手机读
/// `/info`、SETUP 和 `/feedback` 的应答用的是系统的读法，我们写出一份自己读得回来、系统却不认的东西时，手机会问完
/// `/info` 就不往下走，诊断里看不出原因。这里把写的一侧接到一份和我们无关的读法上：
/// `Tools/reference-vectors/plist_writer_bytes.py` 照同一种排法另写了一份，它写出的每一份都交给 plistlib 读回去核过，
/// 还照苹果公开的那份读法核了开读之前对尾部的几条检查；下面的期望值是它打印的。两边字节相同，说明
/// `BinaryPlist.serialize` 写出的就是那两样都过得去的字节。
///
/// 这样对出来一处：编号的宽度我们原先按最大的编号挑，正好 256 个对象时写 1 个字节；系统的读法要求放得下的数比
/// 对象个数多，那样的一份它整份不认（「二百五十六个对象」那一条）。现在和苹果自己写的时候一样按对象个数挑。
///
/// plistlib 和公开的那份读法都不是手机上的那一份，只是手边最近的替身：真手机读不读得了，要等它连进来问过 `/info`
/// 才知道。
final class BinaryPlistWriterReferenceBytesTests: XCTestCase {
    private typealias Value = BinaryPlist.Value

    private func hex(_ value: Value) throws -> String {
        try BinaryPlist.serialize(value).map { String(format: "%02x", $0) }.joined()
    }

    /// 长度和 FNV-1a 64 位，写成脚本打印的样子：「5089 60b284d48ad05725」。
    private func digest(_ value: Value) throws -> String {
        let data = try BinaryPlist.serialize(value)
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        for byte in data { hash = (hash ^ UInt64(byte)) &* 0x100_0000_01B3 }
        return "\(data.count) " + String(format: "%016llx", hash)
    }

    private func integers(_ range: Range<Int64>) -> Value { .array(range.map { .integer($0) }) }

    private func bytes(_ count: UInt8) -> Value { .data(Data(0..<count)) }

    func testSmallDocumentsAreTheReferenceBytes() throws {
        let documents: [(String, Value)] = [
            (
                "真假和小整数",
                .dict([
                    "t": .bool(true), "f": .bool(false), "zero": .integer(0), "one": .integer(1),
                    "byte": .integer(255),
                ])
            ),
            (
                "整数各种宽度的边",
                .array([256, 65535, 65536, 4_294_967_295, 4_294_967_296, Int64.max].map { .integer($0) })
            ),
            (
                "负数和放不进有符号 64 位的",
                .array([.integer(-1), .integer(Int64.min), .uint64(1 << 63), .uint64(UInt64.max)])
            ),
            ("小数", .array([.real(0.0), .real(1.5), .real(-2.25)])),
            (
                "文字",
                .array(
                    [
                        "", "CastLink", "CastLink 触控屏", "🚗", String(repeating: "a", count: 14),
                        String(repeating: "a", count: 15), String(repeating: "a", count: 16),
                        String(repeating: "旋", count: 15),
                    ].map { .string($0) })
            ),
            ("字节", .array([.data(Data()), bytes(14), bytes(15), bytes(16)])),
            ("个数在 14、15、16 的数组", .array([integers(0..<14), integers(0..<15), integers(0..<16)])),
            (
                "十五个键的字典",
                .dict(
                    Dictionary(
                        uniqueKeysWithValues: (0..<15).map {
                            (String(format: "k%02d", $0), Value.integer(Int64($0)))
                        }))
            ),
            (
                "嵌套",
                .dict([
                    "streams": .array([
                        .dict(["type": .integer(110), "dataPort": .integer(7100)]),
                        .dict([
                            "type": .integer(100), "dataPort": .integer(7200), "controlPort": .integer(7201),
                        ]),
                    ]),
                    "eventPort": .integer(7300), "timingPort": .integer(7400),
                    "enabledFeatures": .array([.string("hevc"), .string("viewAreas")]),
                ])
            ),
            ("空的", .dict([:])),
            ("空数组", .array([])),
        ]
        XCTAssertEqual(documents.map(\.0).sorted(), Self.small.keys.sorted())
        for (name, document) in documents {
            XCTAssertEqual(try hex(document), Self.small[name], name)
        }
    }

    func testLargeDocumentsAndTheWholeOfInfoAreTheReferenceBytes() throws {
        func info(audio: Bool, hevc: Bool) -> Value {
            CarPlayReceiverInfo.infoPlist(
                config: CarPlayReceiverInfo.Config(
                    name: "CastLink", deviceID: "02:43:4C:53:44:01", width: 1920, height: 1080, maxFPS: 60,
                    audioEnabled: audio, hevc: hevc))
        }
        let blob = Data((0..<70000).map { UInt8($0 % 251) })
        let documents: [(String, Value)] = [
            // 对象个数在 255、256、257：256 个起编号就要 2 个字节（数组自己算一个）。
            ("二百五十五个对象", integers(0..<254)),
            ("二百五十六个对象", integers(0..<255)),
            ("二百五十七个对象", integers(0..<256)),
            // 偏移表正好落在 255、256、257：256 起偏移就要 2 个字节。
            ("偏移表在 255", .data(Data(count: 244))),
            ("偏移表在 256", .data(Data(count: 245))),
            ("偏移表在 257", .data(Data(count: 246))),
            // 300 个对象：编号要 2 个字节，偏移也过了 255。
            ("三百个数", integers(1000..<1300)),
            // 一大块字节把偏移表顶到 65535 以外：偏移要 4 个字节。
            ("七万字节", .dict(["blob": .data(blob), "after": .string("x")])),
            ("/info 带声音、H.264", info(audio: true, hevc: false)),
            ("/info 不带声音、H.265", info(audio: false, hevc: true)),
        ]
        XCTAssertEqual(documents.map(\.0).sorted(), Self.large.keys.sorted())
        for (name, document) in documents {
            XCTAssertEqual(try digest(document), Self.large[name], name)
        }
    }

    // <向量>
    // 由 Tools/reference-vectors/plist_writer_bytes.py 打印；不要手改。
    private static let small: [String: String] = [
        "真假和小整数":
            "62706c6973743030d50102030405060708090a54627974655166536f6e655174547a65726f10ff081001"
            + "0910000813181a1e202527282a2b0000000000000101000000000000000b000000000000000000000000"
            + "0000002d",
        "整数各种宽度的边":
            "62706c6973743030a601020304050611010011ffff120001000012ffffffff130000000100000000137f"
            + "ffffffffffffff080f12151a1f2800000000000001010000000000000007000000000000000000000000"
            + "00000031",
        "负数和放不进有符号 64 位的":
            "62706c6973743030a40102030413ffffffffffffffff1380000000000000001400000000000000008000"
            + "000000000000140000000000000000ffffffffffffffff080d161f300000000000000101000000000000"
            + "000500000000000000000000000000000041",
        "小数":
            "62706c6973743030a3010203230000000000000000233ff800000000000023c002000000000000080c15"
            + "1e0000000000000101000000000000000400000000000000000000000000000027",
        "文字":
            "62706c6973743030a801020304050607085058436173744c696e6b6c0043006100730074004c0069006e"
            + "006b002089e663a75c4f62d83dde975e61616161616161616161616161615f100f616161616161616161"
            + "6161616161615f1010616161616161616161616161616161616f100f65cb65cb65cb65cb65cb65cb65cb"
            + "65cb65cb65cb65cb65cb65cb65cb65cb0811121b3439485a6d0000000000000101000000000000000900"
            + "00000000000000000000000000008e",
        "字节":
            "62706c6973743030a401020304404e000102030405060708090a0b0c0d4f100f00010203040506070809"
            + "0a0b0c0d0e4f1010000102030405060708090a0b0c0d0e0f080d0e1d2f00000000000001010000000000"
            + "00000500000000000000000000000000000042",
        "个数在 14、15、16 的数组":
            "62706c6973743030a3011020ae02030405060708090a0b0c0d0e0f100010011002100310041005100610"
            + "0710081009100a100b100c100daf100f1112131415161718191a1b1c1d1e1f1000100110021003100410"
            + "051006100710081009100a100b100c100d100eaf10102122232425262728292a2b2c2d2e2f3010001001"
            + "10021003100410051006100710081009100a100b100c100d100e100f080c1b1d1f21232527292b2d2f31"
            + "333537494b4d4f51535557595b5d5f616365677a7c7e80828486888a8c8e909294969800000000000001"
            + "0100000000000000310000000000000000000000000000009a",
        "十五个键的字典":
            "62706c6973743030df100f0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e53"
            + "6b3030536b3031536b3032536b3033536b3034536b3035536b3036536b3037536b3038536b3039536b31"
            + "30536b3131536b3132536b3133536b31341000100110021003100410051006100710081009100a100b10"
            + "0c100d100e08292d3135393d4145494d5155595d616567696b6d6f71737577797b7d7f81000000000000"
            + "0101000000000000001f00000000000000000000000000000083",
        "嵌套":
            "62706c6973743030d401020304050809165f100f656e61626c65644665617475726573596576656e7450"
            + "6f72745773747265616d735a74696d696e67506f7274a20607546865766359766965774172656173111c"
            + "84a20a0fd20b0c0d0e5864617461506f72745474797065111bbc106ed31011121314155b636f6e74726f"
            + "6c506f72745864617461506f72745474797065111c21111c201064111ce80811232d354043485255585d"
            + "666b6e7077838c9194979900000000000001010000000000000017000000000000000000000000000000"
            + "9c",
        "空的":
            "62706c6973743030d0080000000000000101000000000000000100000000000000000000000000000009",
        "空数组":
            "62706c6973743030a0080000000000000101000000000000000100000000000000000000000000000009",
    ]

    private static let large: [String: String] = [
        "二百五十五个对象": "1315 aac59d59cdec2228",
        "二百五十六个对象": "1575 ba6d6d64c7e7b511",
        "二百五十七个对象": "1582 228ffc578e42009d",
        "偏移表在 255": "288 6aa20d744e029418",
        "偏移表在 256": "290 ed6cce08031447c6",
        "偏移表在 257": "291 b4584c57a1c1e18e",
        "三百个数": "2146 c14dbe6329cbbfb1",
        "七万字节": "70084 7fc489f47cefce9e",
        "/info 带声音、H.264": "5097 890cf6b37972e3a7",
        "/info 不带声音、H.265": "2486 0137cdb1e4a48159",
    ]
    // </向量>
}
