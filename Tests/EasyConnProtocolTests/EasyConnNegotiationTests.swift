import Foundation
import XCTest

@testable import EasyConnProtocol

/// 协商尺寸与车机首帧校验。SPS 向量全部是 x264（ffmpeg libx264）对相应分辨率的真实产出。
final class EasyConnNegotiationTests: XCTestCase {
    private let startCode = Data([0, 0, 0, 1])

    private func data(_ hex: String) -> Data {
        var out = Data()
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            out.append(UInt8(hex[index..<next], radix: 16)!)
            index = next
        }
        return out
    }

    /// 车机拿到的首帧：起始码 + SPS + 起始码 + PPS + 起始码 + IDR 片。
    private func firstFrame(sps hex: String) -> Data {
        startCode + data(hex) + startCode + Data([0x68, 0xCE, 0x3C, 0x80]) + startCode
            + Data([0x65, 0x88, 0x84])
    }

    // MARK: - 码流尺寸

    func testStreamSizeRoundsDownToMacroblocks() {
        // 宽屏车机屏区 1908×672：宽不是 16 的倍数。
        XCTAssertTrue(EasyConnCapture.streamSize(requestedWidth: 1908, requestedHeight: 672) == (1904, 672))
        XCTAssertTrue(EasyConnCapture.streamSize(requestedWidth: 2016, requestedHeight: 756) == (2016, 752))
        XCTAssertTrue(EasyConnCapture.streamSize(requestedWidth: 800, requestedHeight: 480) == (800, 480))
        XCTAssertTrue(EasyConnCapture.streamSize(requestedWidth: 17, requestedHeight: 31) == (16, 16))
    }

    // MARK: - 车机视图（触控坐标空间）

    /// 上限：宽或高超过 3840 的请求不照单全收，等比缩小到长边正好是 3840 再对齐；刚好 3840 的不受影响。
    /// 已知最宽的整屏（4032×756）缩成 3840×720：长边一个像素不多削（用小数算会削成 3824）。
    func testRequestsBeyondTheSafetyBoundAreScaledDownKeepingTheirShape() {
        func size(_ width: Int, _ height: Int) -> [Int] {
            let stream = EasyConnCapture.streamSize(requestedWidth: width, requestedHeight: height)
            return [stream.width, stream.height]
        }
        XCTAssertEqual(EasyConnCapture.maximumStreamDimension, 3840)
        XCTAssertEqual(size(1904, 672), [1904, 672], "未超上限的宽屏：不受影响")
        XCTAssertEqual(size(3840, 2160), [3840, 2160], "刚好等于上限")
        XCTAssertEqual(size(4032, 756), [3840, 720], "整屏：缩到 3840，高跟着等比缩（756 → 720）")
        XCTAssertEqual(size(3841, 756), [3840, 752], "超出 1 像素：缩到 3840，高 755 对齐到 752")
        XCTAssertEqual(size(7680, 1512), [3840, 752], "两倍宽：缩成一半（756 → 752）")
        XCTAssertEqual(size(1512, 7680), [752, 3840], "竖着的也一样，按长边算")
        XCTAssertEqual(size(8000, 8000), [3840, 3840])
        XCTAssertEqual(size(100_000, 20), [3840, 16], "缩完不足 16 的一边取 16")
        // 长边缩完正好是上限，不因为小数的误差少一截。
        for width in stride(from: 3841, through: 9000, by: 37) {
            XCTAssertEqual(size(width, 600).first, 3840, "宽 \(width)")
        }
        let custom = EasyConnCapture.streamSize(
            requestedWidth: 4032, requestedHeight: 756, maximumDimension: 2016)
        XCTAssertTrue(custom == (2016, 368), "上限可以另给：4032×756 缩成 2016×378，对齐到 2016×368")
    }

    /// 车机发来的配置：比 4096 大的尺寸照样解析（应答时再缩小），小得出不了画的才拒绝。
    /// 以前超过 4096 就当成坏报文不理，车机等不到应答，握手要干等到时限才失败。
    func testConfigsLargerThanTheSafetyBoundStillParseAndOnlyTinyOnesAreRejected() throws {
        let big = try EasyConnCapture.parse(
            EasyConnCapture.encode(EasyConnCapture.Config(width: 8192, height: 1512)))
        XCTAssertEqual(big.width, 8192)
        XCTAssertEqual(big.height, 1512)
        for (width, height) in [(15, 672), (1908, 15), (0, 0)] {
            XCTAssertThrowsError(
                try EasyConnCapture.parse(
                    EasyConnCapture.encode(EasyConnCapture.Config(width: width, height: height))),
                "\(width)×\(height)")
        }
    }

    func testViewFillsTheAlignedSideExactly() {
        // 1908×672 屏区放 1904×672 码流：高已对齐 → 不缩放，视图就是 1904×672（左右各 2 像素黑边）。
        XCTAssertTrue(
            EasyConnCapture.viewSize(
                requestedWidth: 1908, requestedHeight: 672, streamWidth: 1904, streamHeight: 672)
                == (1904, 672))
        // 2016×756 屏区放 2016×752：宽已对齐 → 视图 2016×752（上下各 2 像素黑边）。
        XCTAssertTrue(
            EasyConnCapture.viewSize(
                requestedWidth: 2016, requestedHeight: 756, streamWidth: 2016, streamHeight: 752)
                == (2016, 752))
        // 本就对齐：视图 = 屏区 = 码流。
        XCTAssertTrue(
            EasyConnCapture.viewSize(
                requestedWidth: 1920, requestedHeight: 720, streamWidth: 1920, streamHeight: 720)
                == (1920, 720))
    }

    func testViewScalesWhenNeitherSideIsAligned() {
        // 1000×500 → 码流 992×496，宽高比不变：视图铺满屏区，是码流的等比放大。
        let view = EasyConnCapture.viewSize(
            requestedWidth: 1000, requestedHeight: 500, streamWidth: 992, streamHeight: 496)
        XCTAssertEqual(view.height, 500)
        XCTAssertTrue((999...1000).contains(view.width), "单精度截断，容许差 1：\(view.width)")
        // 1004×500 → 992×496：按高放大（500/496），宽 = 992×500/496 = 1000，左右留黑边。
        let narrower = EasyConnCapture.viewSize(
            requestedWidth: 1004, requestedHeight: 500, streamWidth: 992, streamHeight: 496)
        XCTAssertEqual(narrower.height, 500)
        XCTAssertTrue((999...1000).contains(narrower.width))
    }

    func testViewSizeToleratesDegenerateStream() {
        XCTAssertTrue(
            EasyConnCapture.viewSize(
                requestedWidth: 800, requestedHeight: 480, streamWidth: 0, streamHeight: 0)
                == (800, 480))
    }

    // MARK: - 视图的留边偏移（触控坐标要加回去的量）

    /// 真接收端上见到过的五种屏参组合下的水平留边偏移 `offsetX` 校验。
    func testViewOffsetMatchesWhatTheRealReceiverLogged() {
        // (屏区宽, 屏区高, 码流宽, 码流高, 预期 offsetX)
        let measured: [(Int, Int, Int, Int, Int)] = [
            (2348, 816, 2336, 816, 6),  // 超宽屏车机
            (1908, 672, 1904, 672, 2),  // 宽屏车机 1908×672
            (720, 1280, 720, 1280, 0),  // 竖屏，码流与屏区一样大
            (1908, 672, 1280, 720, 357),  // 宽屏里放 16:9
            (1908, 672, 384, 672, 762),  // 宽屏里放竖流
        ]
        for (areaWidth, areaHeight, streamWidth, streamHeight, offsetX) in measured {
            let offset = EasyConnCapture.viewOffset(
                requestedWidth: areaWidth, requestedHeight: areaHeight, streamWidth: streamWidth,
                streamHeight: streamHeight)
            XCTAssertEqual(offset.x, offsetX, "\(areaWidth)×\(areaHeight) 放 \(streamWidth)×\(streamHeight)")
            XCTAssertEqual(offset.y, 0, "这五种都是左右留边，纵向没有")
        }
    }

    /// 上下留边时偏移在纵向（与横向相同按等比缩放居中计算）：
    /// 2016×756 屏区放 2016×752，视图 2016×752，上下各 2。
    func testViewOffsetIsVerticalWhenTheViewIsLetterboxed() {
        let offset = EasyConnCapture.viewOffset(
            requestedWidth: 2016, requestedHeight: 756, streamWidth: 2016, streamHeight: 752)
        XCTAssertEqual(offset.x, 0)
        XCTAssertEqual(offset.y, 2)
    }

    /// 留边是奇数像素时向下整除 2；码流尺寸非法时没有偏移。
    func testViewOffsetTruncatesAndToleratesDegenerateStream() {
        // 1907×672 屏区放 1904×672：留边 3，整除 2 得 1。
        let odd = EasyConnCapture.viewOffset(
            requestedWidth: 1907, requestedHeight: 672, streamWidth: 1904, streamHeight: 672)
        XCTAssertEqual(odd.x, 1)
        XCTAssertEqual(odd.y, 0)
        let degenerate = EasyConnCapture.viewOffset(
            requestedWidth: 800, requestedHeight: 480, streamWidth: 0, streamHeight: 0)
        XCTAssertEqual(degenerate.x, 0)
        XCTAssertEqual(degenerate.y, 0)
    }

    // MARK: - 首帧尺寸校验

    /// 首帧尺寸校验按「宏块数 × 16」计算宽高（不应用裁剪）：对齐的尺寸原样得出，不对齐的向上取整到 16 的倍数。
    func testCarComputesMacroblockSizeFromRealEncoderSPS() throws {
        let vectors: [(name: String, sps: String, width: Int, height: Int)] = [
            ("1904x672 High", "67640020acd94077055b011000000300100000030020f1831960", 1904, 672),
            ("1908x672 High（宽裁剪 4）", "67640020acd94078055e7f011000000300100000030020f1831960", 1920, 672),
            ("2016x752 High", "67640028acd9407e05fb011000000300100000030020f1831960", 2016, 752),
            ("2016x756 High（高裁剪 12）", "67640028acd9407e061f9f011000000300100000030020f1831960", 2016, 768),
            ("1908x672 Baseline", "6742c020d90078055e7f011000000300100000030020f1832480", 1920, 672),
            ("800x480 High", "67640016acd940c83db011000003000100000300020f162d96", 800, 480),
            ("1920x720 Main", "674d4028eca03c02dd80880000030008000003001078c18cb0", 1920, 720),
            ("1080p High", "67640028acb200f0044fcb8088000003000800000301e078c19240", 1920, 1088),
            (
                "AVC-Intra（SPS 内带缩放矩阵）",
                "677a1029b6d420223319c6632321011198ce331918210256b93d7d7e4fe33f11f19e08b88c5443c0"
                    + "780227e270110000030001000003003284",
                1920, 1088
            ),
        ]
        for vector in vectors {
            let size = try XCTUnwrap(
                EasyConnFirstFrameCheck.codedSize(firstFrame: firstFrame(sps: vector.sps)),
                vector.name)
            XCTAssertEqual(size.width, vector.width, vector.name)
            XCTAssertEqual(size.height, vector.height, vector.name)
        }
    }

    /// 应答了车机请求的原始尺寸（1908×672）而码流是 1920 宏块宽 → 车机丢帧。
    /// 应答并出图 1904×672 → 放行。
    func testCheckPassesOnlyWhenRepliedSizeIsTheMacroblockSize() {
        let cropped = firstFrame(sps: "67640020acd94078055e7f011000000300100000030020f1831960")
        XCTAssertFalse(
            EasyConnFirstFrameCheck.accepts(firstFrame: cropped, repliedWidth: 1908, repliedHeight: 672),
            "码流宏块宽 1920 ≠ 应答 1908")

        let aligned = firstFrame(sps: "67640020acd94077055b011000000300100000030020f1831960")
        XCTAssertTrue(
            EasyConnFirstFrameCheck.accepts(firstFrame: aligned, repliedWidth: 1904, repliedHeight: 672))
        XCTAssertFalse(
            EasyConnFirstFrameCheck.accepts(firstFrame: aligned, repliedWidth: 1904, repliedHeight: 688))
    }

    /// 首帧不是以 SPS 打头（比如一个增量帧）：按 SPS 解析得出的尺寸对不上，校验不通过。
    func testNonParameterSetFrameIsRejected() {
        let delta = startCode + Data([0x41, 0x9A, 0x24, 0x6C, 0x41, 0xFF, 0x10, 0x20, 0x30])
        XCTAssertFalse(
            EasyConnFirstFrameCheck.accepts(firstFrame: delta, repliedWidth: 1904, repliedHeight: 672))
    }

    /// 本端核对码流尺寸时，参数集完整则与 `codedSize` 结果一致（后面跟不跟别的 NAL 都一样）；
    /// 参数集残缺、还没读完宽高就到达首个 NAL 末尾时，返回 nil 而非继续向后续 NAL 越界读出无关数值。
    func testSizeIsOnlyReportedWhenItWasReadFromTheParameterSetItself() throws {
        let complete = "67640020acd94077055b011000000300100000030020f1831960"
        let rest = startCode + Data([0x68, 0xCE, 0x3C, 0x80]) + startCode + Data([0x65, 0x88, 0x84, 0x21])
        func size(_ frame: Data) -> String {
            EasyConnFirstFrameCheck.codedSizeReadFromStream(firstFrame: frame).map {
                "\($0.width)x\($0.height)"
            }
                ?? "读不出"
        }
        XCTAssertEqual(size(startCode + data(complete)), "1904x672", "只有参数集")
        XCTAssertEqual(size(startCode + data(complete) + rest), "1904x672", "后面跟着别的 NAL")
        XCTAssertEqual(
            size(startCode + data(complete) + Data([0, 0, 1, 0x68, 0xCE, 0x3C, 0x80])), "1904x672",
            "三字节起始码隔开的也认得出参数集到哪为止")
        // 这份参数集的宽高在第 10 个字节读完：截到那里刚好够，再少一个字节就不够。
        XCTAssertEqual(size(startCode + data(String(complete.prefix(20))) + rest), "1904x672")
        XCTAssertEqual(size(startCode + data(String(complete.prefix(18))) + rest), "读不出", "高读到一半")
        XCTAssertEqual(size(startCode + data(String(complete.prefix(16))) + rest), "读不出", "只读到宽")

        // 占位的参数集（测试码流里常见）：五个字节，读不到宽高。
        let placeholder = startCode + Data([0x67, 0x42, 0x00, 0x1F, 0xAB])
        XCTAssertEqual(size(placeholder), "读不出")
        XCTAssertEqual(size(placeholder + rest), "读不出")
        let shortCodes = Data([0, 0, 1, 0x68, 0xCE, 0x3C, 0x80, 0, 0, 1, 0x65, 0x88, 0x84, 0x21])
        XCTAssertEqual(size(placeholder + shortCodes), "读不出", "后面的 NAL 用三字节起始码隔开也一样")
        XCTAssertNotNil(
            EasyConnFirstFrameCheck.codedSize(firstFrame: placeholder + rest),
            "宽松解析不检查首个 NAL 边界，仍会产出数值")

        XCTAssertEqual(size(Data()), "读不出")
        XCTAssertEqual(size(Data([0, 0, 0, 1, 0x67])), "读不出")
    }

    func testShortOrGarbageInputNeverCrashes() {
        XCTAssertNil(EasyConnFirstFrameCheck.codedSize(firstFrame: Data()))
        XCTAssertNil(EasyConnFirstFrameCheck.codedSize(firstFrame: Data([0, 0, 0, 1, 0x67])))
        var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
        for length in 6..<200 {
            var bytes = Data(count: length)
            for index in 0..<length {
                seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                bytes[index] = UInt8(truncatingIfNeeded: seed >> 33)
            }
            _ = EasyConnFirstFrameCheck.codedSize(firstFrame: bytes)
            _ = EasyConnFirstFrameCheck.codedSize(firstFrame: Data(repeating: 0, count: length))
            _ = EasyConnFirstFrameCheck.codedSize(firstFrame: Data(repeating: 0xFF, count: length))
            _ = EasyConnFirstFrameCheck.codedSizeReadFromStream(firstFrame: bytes)
            _ = EasyConnFirstFrameCheck.codedSizeReadFromStream(firstFrame: Data(repeating: 0, count: length))
        }
    }
}
