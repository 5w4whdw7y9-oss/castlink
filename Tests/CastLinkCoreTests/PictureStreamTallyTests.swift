import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CarPlayLoopback

/// 画面连接上「手机实际发来的码流长什么样」的那几个数（`PictureStreamTally`）：写进诊断的只有数，
/// 而且数得对——头一回真连上的时候，判断「手机出的是不是我们要的尺寸」靠的就是它。
final class PictureStreamTallyTests: XCTestCase {
    private let startCode = Data([0, 0, 0, 1])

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

    private func described(_ fields: [(String, String)]) -> [String] {
        fields.map { "\($0.0)=\($0.1)" }
    }

    // MARK: 参数集里写了什么

    /// H.264：档次、级别、裁剪后的真实尺寸、参考帧数、显示顺序的编法，外加这一份有几个参数集、多少字节。
    func testAnH264ParameterSetIsDescribedByItsNumbers() {
        let sps = SyntheticH264.sps(displayWidth: 1920, displayHeight: 1080, profile: .high)
        let sets = startCode + sps + startCode + SyntheticH264.pps
        let fields = described(PictureStreamTally.describe(sets, codec: .h264))
        XCTAssertEqual(Array(fields.prefix(2)), ["sets=2", "bytes=\(sets.count)"])
        XCTAssertTrue(fields.contains("profile=100"), "\(fields)")
        XCTAssertTrue(fields.contains("size=1920x1080"), "高 1080 不是 16 的整数倍：要的是裁剪之后的数。\(fields)")
        XCTAssertTrue(fields.contains { $0.hasPrefix("level=") }, "\(fields)")
        XCTAssertTrue(fields.contains { $0.hasPrefix("refs=") }, "\(fields)")
        XCTAssertTrue(fields.contains { $0.hasPrefix("pocType=") }, "\(fields)")

        let small =
            startCode + SyntheticH264.sps(displayWidth: 1904, displayHeight: 672) + startCode
            + SyntheticH264.pps
        XCTAssertEqual(
            described(PictureStreamTally.describe(small, codec: .h264)),
            [
                "sets=2", "bytes=\(small.count)", "profile=66", "constraints=192", "level=40",
                "size=1904x672",
                "refs=1", "pocType=2",
            ], "约束标志是参数集里那一个字节，记成数（192 = 0xC0）")
    }

    /// H.265：档次、级别、尺寸、层、位深（真编码器编出来的参数集，数来自 ffprobe——和 `HEVCSPSTests` 同一份）。
    func testAnH265ParameterSetIsDescribedByItsNumbers() {
        let vps = data("40010c01ffff022000000300900000030000030078928090")
        let sps = data(
            "420101022000000300900000030000030078a003c08010e4d964a924caf0168080000003008000000f04")
        let pps = data("4401c172b46240")
        let sets = startCode + vps + startCode + sps + startCode + pps
        XCTAssertEqual(
            described(PictureStreamTally.describe(sets, codec: .h265)),
            [
                "sets=3", "bytes=\(sets.count)", "profile=2", "level=120", "size=1920x1080", "tier=main",
                "bitDepth=10",
            ])
    }

    /// 读不出来的照实写：没有序列参数集是 `missing`，有但读不通是 `failed`——不猜、不留空，也不带出它的字节。
    func testAnUnreadableParameterSetSaysSoInsteadOfGuessing() {
        let onlyPPS = startCode + SyntheticH264.pps
        XCTAssertEqual(
            described(PictureStreamTally.describe(onlyPPS, codec: .h264)),
            ["sets=1", "bytes=\(onlyPPS.count)", "parse=missing"])

        // 用例里常用的那种五个字节的假参数集：是序列参数集的头，后面读不通。
        let stub =
            startCode + Data([0x67, 0x42, 0x00, 0x1F, 0xAB]) + startCode + Data([0x68, 0xCE, 0x3C, 0x80])
        XCTAssertEqual(
            described(PictureStreamTally.describe(stub, codec: .h264)),
            ["sets=2", "bytes=\(stub.count)", "parse=failed"])

        XCTAssertEqual(
            described(PictureStreamTally.describe(Data([1, 2, 3]), codec: .h264)),
            ["sets=0", "bytes=3", "parse=missing"], "连起始码都没有的")
        XCTAssertEqual(
            described(PictureStreamTally.describe(stub, codec: .h265)),
            ["sets=2", "bytes=\(stub.count)", "parse=missing"], "按 H.265 去读一份 H.264 的参数集")
    }

    /// 同一份参数集只记一回（每个关键帧都自带同一份的手机不会把记录占满）；换了的再记，最多记几回。
    func testTheSameParameterSetsAreNotedOnceAndChangedOnesOnlyAFewTimes() {
        var tally = PictureStreamTally()
        func sets(_ width: Int) -> Data {
            startCode + SyntheticH264.sps(displayWidth: width, displayHeight: 720) + startCode
                + SyntheticH264.pps
        }
        XCTAssertNotNil(tally.parameterSetsArrived(sets(1280), codec: .h264))
        XCTAssertNil(tally.parameterSetsArrived(sets(1280), codec: .h264), "同一份不再记")
        let changed = tally.parameterSetsArrived(sets(960), codec: .h264)
        XCTAssertEqual(changed.map(described)?.contains("size=960x720"), true, "换了尺寸的要记")
        XCTAssertNotNil(tally.parameterSetsArrived(sets(1280), codec: .h264), "换回去也是换")
        XCTAssertNotNil(tally.parameterSetsArrived(sets(640), codec: .h264))
        XCTAssertEqual(PictureStreamTally.parameterSetNotes, 4)
        XCTAssertNil(tally.parameterSetsArrived(sets(800), codec: .h264), "名额用完了不再记")
    }

    // MARK: 各种单元各来了多少、隔了多久

    /// 从第一个单元到最近一个单元隔了多少毫秒（和画面帧数放在一起就是手机实际每秒出几帧）。数种类的那一段
    /// 数满之后照样往下量；没有钟就没有这一项。
    func testTheSpanRunsFromTheFirstUnitToTheLatestOne() {
        let delta = startCode + Data([0x41, 0x9A, 0x00])
        var tally = PictureStreamTally()
        XCTAssertNil(tally.spanMs, "一个单元都没来过")
        _ = tally.count(delta, codec: .h264, at: Instant(nanos: 5_000_000_000))
        XCTAssertEqual(tally.spanMs, 0)
        _ = tally.count(delta, codec: .h264, at: Instant(nanos: 5_250_000_000))
        XCTAssertEqual(tally.spanMs, 250)
        // 每 16 毫秒一个，再来 200 个（早就过了数种类的那 120 个）。
        for index in 1...200 {
            _ = tally.count(
                delta, codec: .h264, at: Instant(nanos: 5_250_000_000 + Int64(index) * 16_000_000))
        }
        XCTAssertEqual(tally.spanMs, 250 + 200 * 16)

        var blind = PictureStreamTally()
        _ = blind.count(delta, codec: .h264)
        _ = blind.count(delta, codec: .h264)
        XCTAssertNil(blind.spanMs, "没有钟：不写这一项，不写成 0")
    }

    /// 数种类只数开头那一段；数满的那一下说一声（只说一次）；最大的单元一直记到最后。
    func testUnitKindsAreCountedOverTheOpeningStretchOnly() {
        var tally = PictureStreamTally()
        XCTAssertEqual(tally.histogram, "none")
        let sets = startCode + Data([0x67, 0x42, 0x00, 0x1F]) + startCode + Data([0x68, 0xCE])
        // 关键帧：分隔符 + 补充信息 + 两个片。
        let keyframe =
            startCode + Data([0x09, 0xF0]) + startCode + Data([0x06, 0x05, 0x01]) + startCode
            + Data([0x65, 0x88, 0x01]) + startCode + Data([0x65, 0x88, 0x02])
        let delta = startCode + Data([0x41, 0x9A, 0x00])

        var filledAt: [Int] = []
        XCTAssertFalse(tally.count(sets, codec: .h264))
        XCTAssertFalse(tally.count(keyframe, codec: .h264))
        for index in 2..<PictureStreamTally.sampledUnits + 40 {
            if tally.count(delta, codec: .h264) { filledAt.append(index + 1) }
        }
        XCTAssertEqual(filledAt, [PictureStreamTally.sampledUnits], "数满的那一下说一声，只说一次")
        let deltas = PictureStreamTally.sampledUnits - 2
        XCTAssertEqual(tally.histogram, "1:\(deltas),5:2,6:1,7:1,8:1,9:1", "后面 40 个不再数")
        XCTAssertEqual(tally.mostSlices, 2, "一个单元里最多两个片")
        XCTAssertEqual(tally.largest, keyframe.count)

        let big = startCode + Data([0x41]) + Data(repeating: 0x55, count: 5000)
        XCTAssertFalse(tally.count(big, codec: .h264))
        XCTAssertEqual(tally.largest, big.count, "大小一直记，不止开头那一段")
        XCTAssertEqual(tally.histogram, "1:\(deltas),5:2,6:1,7:1,8:1,9:1")
    }

    /// H.265 的种类号在头一个字节的中间六位；片是 0…31。
    func testH265UnitKindsAreReadFromTheirOwnHeaderLayout() {
        var tally = PictureStreamTally()
        // 种类 32（VPS）、33（SPS）、34（PPS）、19（关键帧片）、1（普通片）：头一个字节 = 种类 << 1。
        let unit = [32, 33, 34, 19, 1].reduce(Data()) { $0 + startCode + Data([UInt8($1 << 1), 0x01, 0xAA]) }
        _ = tally.count(unit, codec: .h265)
        XCTAssertEqual(tally.histogram, "1:1,19:1,32:1,33:1,34:1")
        XCTAssertEqual(tally.mostSlices, 2)
    }

    /// 结构不对的单元（没有起始码）：只算大小，不记种类，不出错。
    func testAUnitWithoutStartCodesOnlyCountsItsSize() {
        var tally = PictureStreamTally()
        _ = tally.count(Data([1, 2, 3, 4, 5, 6]), codec: .h264)
        XCTAssertEqual(tally.histogram, "none")
        XCTAssertEqual(tally.largest, 6)
        XCTAssertEqual(tally.mostSlices, 0)
    }
}
