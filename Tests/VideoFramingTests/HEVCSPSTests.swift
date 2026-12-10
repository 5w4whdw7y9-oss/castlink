import Foundation
import XCTest

@testable import VideoFraming

/// H.265 SPS 解析与 hvcC 配置记录。真值来自 ffmpeg 8 + libx265：码流由 x265 编出，
/// 宽高/档次/级别取自 ffprobe，hvcC 取自 `ffmpeg -c copy -tag:v hvc1` 复用出的 MP4（逐字节比对）。
final class HEVCSPSTests: XCTestCase {
    private struct Fixture {
        let name: String
        let vps: String
        let sps: String
        let pps: String
        let hvcC: String
        let width: Int
        let height: Int
        let profileIDC: UInt8
        let levelIDC: UInt8
        let bitDepth: Int
        let codec: String
    }

    private func data(_ hex: String) -> Data {
        var out = Data()
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            out.append(UInt8(hex[index..<next], radix: 16) ?? 0)
            index = next
        }
        return out
    }

    /// main240：320x240 Main 档；crop242：322x242（编码尺寸按最小编码单元补齐，靠一致性窗口裁回来）；
    /// main10_1080：1920x1080 Main 10 档（10 位，高度 1080 同样要裁剪）。
    private let fixtures: [Fixture] = [
        Fixture(
            name: "main240", vps: "40010c01ffff01600000030090000003000003003c928090",
            sps: "42010101600000030090000003000003003ca00a080f16592a4932bc05a020000003002000000303c1",
            pps: "4401c172b46240",
            hvcC:
                "0101600000009000000000003cf000fcfdf8f800000f03a00001001840010c01ffff01600000030090000003000003003c928090a10001002942010101600000030090000003000003003ca00a080f16592a4932bc05a020000003002000000303c1a2000100074401c172b46240",
            width: 320, height: 240, profileIDC: 1, levelIDC: 60, bitDepth: 8,
            codec: "hvc1.1.6.L60.90"),
        Fixture(
            name: "crop242", vps: "40010c01ffff01600000030090000003000003003c928090",
            sps: "42010101600000030090000003000003003ca00a480f9c926592a4932bc05a020000030002000003003c10",
            pps: "4401c172b46240",
            hvcC:
                "0101600000009000000000003cf000fcfdf8f800000f03a00001001840010c01ffff01600000030090000003000003003c928090a10001002b42010101600000030090000003000003003ca00a480f9c926592a4932bc05a020000030002000003003c10a2000100074401c172b46240",
            width: 322, height: 242, profileIDC: 1, levelIDC: 60, bitDepth: 8,
            codec: "hvc1.1.6.L60.90"),
        Fixture(
            name: "main10_1080", vps: "40010c01ffff022000000300900000030000030078928090",
            sps: "420101022000000300900000030000030078a003c08010e4d964a924caf0168080000003008000000f04",
            pps: "4401c172b46240",
            hvcC:
                "01022000000090000000000078f000fcfdfafa00000f03a00001001840010c01ffff022000000300900000030000030078928090a10001002a420101022000000300900000030000030078a003c08010e4d964a924caf0168080000003008000000f04a2000100074401c172b46240",
            width: 1920, height: 1080, profileIDC: 2, levelIDC: 120, bitDepth: 10,
            codec: "hvc1.2.4.L120.90"),
    ]

    func testParsesProfileLevelDepthAndCroppedSize() throws {
        for fixture in fixtures {
            let sps = try HEVCSPS.parse(data(fixture.sps))
            XCTAssertEqual(sps.width, fixture.width, fixture.name)
            XCTAssertEqual(sps.height, fixture.height, fixture.name)
            XCTAssertEqual(sps.profileIDC, fixture.profileIDC, fixture.name)
            XCTAssertEqual(sps.levelIDC, fixture.levelIDC, fixture.name)
            XCTAssertEqual(sps.bitDepthLuma, fixture.bitDepth, fixture.name)
            XCTAssertEqual(sps.bitDepthChroma, fixture.bitDepth, fixture.name)
            XCTAssertEqual(sps.chromaFormatIDC, 1, fixture.name)
            XCTAssertFalse(sps.tierFlag, fixture.name)
            XCTAssertEqual(sps.profileSpace, 0, fixture.name)
        }
    }

    func testCodecStringMatchesRFC6381Form() throws {
        for fixture in fixtures {
            XCTAssertEqual(try HEVCSPS.parse(data(fixture.sps)).codecString(), fixture.codec, fixture.name)
        }
        let hev1 = try HEVCSPS.parse(data(fixtures[0].sps)).codecString(sampleEntry: "hev1")
        XCTAssertEqual(hev1, "hev1.1.6.L60.90")
    }

    /// 手机这头算的串（MSE 那条路）和页面里算的（WebCodecs 那条路，`Tools/browser-e2e` 的 hvc-codec-string）
    /// 对着同一批 libx265 码流。该得到的串不是照这里的算法推的：ffmpeg 写 HLS 主清单时的 CODECS、mp4box.js 读
    /// ffmpeg 写的初始化段报的 codec，两家一样的直接用；约束标志占到第二个字节的那三种，ffmpeg 的清单只取那个
    /// 字节的高四位，因此采用符合 ISO/IEC 14496-15 附录 E（六字节逐字节输出、省略末尾零字节）的 mp4box.js 结果。
    func testCodecStringAgreesWithOtherToolsOnTenEncoderStreams() throws {
        let streams: [(sps: String, codec: String)] = [
            // Main，1920×1080 60 帧
            (
                "42010101600000030090000003000003007ba003c0801107cb965654a4c2f0168080000003008000001e04",
                "hvc1.1.6.L123.90"
            ),
            // Main 10，1920×1080 60 帧
            (
                "42010102200000030090000003000003007ba003c0801107cad965654a4c2f016808000003000800000301e040",
                "hvc1.2.4.L123.90"
            ),
            // Main，320×240
            (
                "42010101600000030090000003000003003ca00a080f16595952930bc05a020000030002000003003c10",
                "hvc1.1.6.L60.90"
            ),
            // Main，3840×2160 60 帧
            (
                "420101016000000300900000030000030099a001e020021c5965654a4c2f016808000003000800000301e040",
                "hvc1.1.6.L153.90"
            ),
            // Main，隔行（参数集前面还有别的单元）
            (
                "420101016000000300400000030000030078a003c0801107cb965654a4c2f0168680000003008000000f04",
                "hvc1.1.6.L120.40"
            ),
            // Main，高层
            (
                "420101216000000300900000030000030078a003c0801107cb965654a4c2f0168080000003008000000f04",
                "hvc1.1.6.H120.90"
            ),
            // Main 10，高层
            (
                "420101222000000300900000030000030099a003c0801107cad965654a4c2f016808000003000800000300f040",
                "hvc1.2.4.H153.90"
            ),
            // 扩展档 4:4:4（约束标志占两个字节）
            (
                "4201010408000003009e0800000300005d9000501005a2cb2b2a5261780b4040000003004000000782",
                "hvc1.4.10.L93.9E.8"
            ),
            // 扩展档 4:2:2 10 位
            (
                "4201010408000003009d0800000300005db00280802d136595952930bc05a020000003002000000303c1",
                "hvc1.4.10.L93.9D.8"
            ),
            // 扩展档 12 位
            (
                "420101040800000300998800000300005da00280802d114a595952930bc05a020000030002000003003c10",
                "hvc1.4.10.L93.99.88"
            ),
        ]
        for stream in streams {
            XCTAssertEqual(try HEVCSPS.parse(data(stream.sps)).codecString(), stream.codec)
        }

        // 真编码器出不来的几种：改第一种的档次信息里的字节（去掉填充字节之后的第 1 到 12 个：档次空间 / 层 /
        // 档次、兼容标志 4 个、约束标志 6 个、级别），再把填充字节加回去。参照同样来自 mp4box.js（改 hvcC 里同一
        // 位置的字节）；只有「兼容标志两头都有」那一行 mp4box.js 自己写成了负数，那一行照标准。
        let original = data(streams[0].sps)
        XCTAssertEqual(Self.escaped(Self.unescaped(original.dropFirst(2))), Data(original.dropFirst(2)))
        let synthetic: [(patch: [(Int, UInt8)], codec: String)] = [
            ([(1, 0x41)], "hvc1.A1.6.L123.90"),
            ([(1, 0x81)], "hvc1.B1.6.L123.90"),
            ([(1, 0xFF), (12, 255)], "hvc1.C31.6.H255.90"),
            ([(1, 0x11)], "hvc1.17.6.L123.90"),
            ([(2, 0xE0), (5, 0x01)], "hvc1.1.80000007.L123.90"),
            // 一个零后面的 3 不是填充字节；中间的零字节照写。
            ([(8, 3)], "hvc1.1.6.L123.90.0.3"),
            ([(11, 1)], "hvc1.1.6.L123.90.0.0.0.0.1"),
            // 约束全零：整段省掉。
            ([(6, 0)], "hvc1.1.6.L123"),
        ]
        for row in synthetic {
            var rbsp = Self.unescaped(original.dropFirst(2))
            for (offset, value) in row.patch { rbsp[offset] = value }
            let nal = Data(original.prefix(2)) + Self.escaped(rbsp)
            XCTAssertEqual(try HEVCSPS.parse(nal).codecString(), row.codec)
        }
    }

    /// 防伪起始码的填充字节（H.265 7.4.2）：两个零字节之后要是跟着 0–3，前面插一个 3；读的时候去掉。
    private static func unescaped(_ payload: Data) -> Data {
        var out = Data()
        var zeros = 0
        for byte in payload {
            if zeros >= 2 && byte == 3 {
                zeros = 0
                continue
            }
            out.append(byte)
            zeros = byte == 0 ? zeros + 1 : 0
        }
        return out
    }

    private static func escaped(_ rbsp: Data) -> Data {
        var out = Data()
        var zeros = 0
        for byte in rbsp {
            if zeros >= 2 && byte <= 3 {
                out.append(3)
                zeros = 0
            }
            out.append(byte)
            zeros = byte == 0 ? zeros + 1 : 0
        }
        return out
    }

    func testConfigurationRecordIsByteIdenticalToFFmpeg() throws {
        for fixture in fixtures {
            // 顺序故意打乱、PPS 重复给一次：记录里仍按 VPS、SPS、PPS 排，重复的只留一份。
            let sets = [data(fixture.pps), data(fixture.sps), data(fixture.vps), data(fixture.pps)]
            let built = try XCTUnwrap(HEVCConfigurationRecord.build(parameterSets: sets), fixture.name)
            XCTAssertEqual(built.record, data(fixture.hvcC), fixture.name)
            XCTAssertEqual(built.sps.width, fixture.width)
        }
    }

    func testRecordNeedsAllThreeKindsOfParameterSets() {
        let fixture = fixtures[0]
        XCTAssertNil(HEVCConfigurationRecord.build(parameterSets: [data(fixture.sps), data(fixture.pps)]))
        XCTAssertNil(HEVCConfigurationRecord.build(parameterSets: [data(fixture.vps), data(fixture.pps)]))
        XCTAssertNil(HEVCConfigurationRecord.build(parameterSets: [data(fixture.vps), data(fixture.sps)]))
        XCTAssertNil(HEVCConfigurationRecord.build(parameterSets: []))
    }

    func testRejectsNonSPSAndTruncatedInput() {
        let fixture = fixtures[0]
        XCTAssertThrowsError(try HEVCSPS.parse(data(fixture.vps)), "VPS 不是 SPS")
        XCTAssertThrowsError(try HEVCSPS.parse(Data()))
        let sps = data(fixture.sps)
        // 任意位置截断都只能是抛错或给出一个结果，不能越界崩溃；截到 16 字节以内时字段读不全，必须抛错。
        for length in 0..<sps.count {
            let truncated = sps.prefix(length)
            if length <= 16 {
                XCTAssertThrowsError(try HEVCSPS.parse(truncated), "截到 \(length) 字节")
            } else {
                _ = try? HEVCSPS.parse(truncated)
            }
        }
    }

    func testFuzzNeverCrashes() {
        // 只验「不崩」：种子固定，真崩了每一遍都崩在同一份输入上。
        var rng = SeededGenerator(seed: SeededGenerator.seedForThisRun)
        let seed = [UInt8](data(fixtures[2].sps))
        for _ in 0..<20_000 {
            var bytes = seed
            for _ in 0..<Int.random(in: 1...6, using: &rng) {
                bytes[Int.random(in: 2..<bytes.count, using: &rng)] = UInt8.random(in: 0...255, using: &rng)
            }
            if Bool.random(using: &rng) { bytes.removeLast(Int.random(in: 0..<bytes.count - 2, using: &rng)) }
            _ = try? HEVCSPS.parse(Data(bytes))
            _ = HEVCConfigurationRecord.build(parameterSets: [
                Data(bytes), Data(seed), Data([0x40, 0x01]), Data([0x44, 0x01]),
            ])
        }
    }
}
