#if canImport(VideoToolbox)
import AppleMedia
import CastLinkPorts
import CoreVideo
import Foundation
import XCTest

/// 送编码器之前的旋转（`PixelBufferStorage.rotated`）：方向逐像素核对。
/// 画面 4×2，左上角做记号；顺时针转 90°、180°、270° 之后记号应当分别落在右上、右下、左下。
final class PixelBufferRotationTests: XCTestCase {
    private struct Turn {
        let turns: QuarterTurns
        let width: Int
        let height: Int
        /// 原图左上角的记号转过之后的位置。
        let mark: [Int]
        /// 原图色度一行两对 (0x11,0x22)(0x33,0x44)，转过之后逐行应当是什么。
        let chroma: [[[UInt8]]]
    }

    private let table: [Turn] = [
        Turn(turns: .one, width: 2, height: 4, mark: [1, 0], chroma: [[[0x11, 0x22]], [[0x33, 0x44]]]),
        Turn(turns: .two, width: 4, height: 2, mark: [3, 1], chroma: [[[0x33, 0x44], [0x11, 0x22]]]),
        Turn(turns: .three, width: 2, height: 4, mark: [0, 3], chroma: [[[0x33, 0x44]], [[0x11, 0x22]]]),
    ]

    func testBGRARotatesClockwise() throws {
        for turn in table {
            let source = try XCTUnwrap(
                PixelBufferFixtures.solid(width: 4, height: 2, format: kCVPixelFormatType_32BGRA, shade: 0))
            PixelBufferFixtures.write([0xAB], to: source, plane: nil)
            let turned = try PixelBufferStorage(source).rotated(clockwise: turn.turns).buffer
            XCTAssertEqual(CVPixelBufferGetWidth(turned), turn.width, "转 \(turn.turns) 之后的宽")
            XCTAssertEqual(CVPixelBufferGetHeight(turned), turn.height, "转 \(turn.turns) 之后的高")
            XCTAssertEqual(
                PixelBufferFixtures.positions(of: 0xAB, in: turned, plane: nil, bytesPerPixel: 4),
                [turn.mark],
                "转 \(turn.turns) 之后记号的位置")
        }
    }

    /// 双平面 4:2:0：亮度记号的落点对，色度的 Cb/Cr 对不被拆开、位置跟着转。
    func testBiPlanarRotatesClockwiseKeepingChromaPairs() throws {
        for turn in table {
            let source = try XCTUnwrap(
                PixelBufferFixtures.solid(
                    width: 4, height: 2, format: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, shade: 0))
            PixelBufferFixtures.write([0xAB], to: source, plane: 0)
            PixelBufferFixtures.write([0x11, 0x22, 0x33, 0x44], to: source, plane: 1)
            let turned = try PixelBufferStorage(source).rotated(clockwise: turn.turns).buffer
            XCTAssertEqual(CVPixelBufferGetWidth(turned), turn.width, "转 \(turn.turns) 之后的宽")
            XCTAssertEqual(CVPixelBufferGetHeight(turned), turn.height, "转 \(turn.turns) 之后的高")
            XCTAssertEqual(
                PixelBufferFixtures.positions(of: 0xAB, in: turned, plane: 0, bytesPerPixel: 1), [turn.mark],
                "转 \(turn.turns) 之后亮度记号的位置")
            XCTAssertEqual(PixelBufferFixtures.chromaRows(turned), turn.chroma, "转 \(turn.turns) 之后的色度")
        }
    }

    func testZeroTurnsReturnsTheSameBuffer() throws {
        let source = try XCTUnwrap(
            PixelBufferFixtures.solid(width: 4, height: 2, format: kCVPixelFormatType_32BGRA, shade: 7))
        let same = try PixelBufferStorage(source).rotated(clockwise: .zero).buffer
        XCTAssertTrue(same === source, "不转时不应当新建缓冲")
    }

    /// 转过的画面带着来源画面的颜色标记；丢了的话编码器按没有标记的画面处理。
    func testRotationKeepsColorAttachments() throws {
        let source = try XCTUnwrap(
            PixelBufferFixtures.solid(
                width: 64, height: 32, format: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, shade: 0))
        CVBufferSetAttachment(
            source, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        let turned = try PixelBufferStorage(source).rotated(clockwise: .one).buffer
        let attachments = CVBufferCopyAttachments(turned, .shouldPropagate) as? [String: Any]
        XCTAssertEqual(
            attachments?[kCVImageBufferYCbCrMatrixKey as String] as? String,
            kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String)
    }

    /// 从缓冲池拿目标缓冲的那条路（编码器走的就是它）：结果与不用池的逐字节相同。
    /// 每一轮的结果用完就放，后面几轮拿到的是回收的缓冲——上一轮的内容不能留在里面。
    func testPooledRotationMatchesUnpooled() throws {
        let formats: [OSType] = [kCVPixelFormatType_32BGRA, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
        for format in formats {
            let pool = RotationBufferPool()
            for round in 0..<8 {
                for turn in table {
                    let source = try XCTUnwrap(
                        PixelBufferFixtures.patterned(width: 48, height: 32, format: format, seed: round))
                    let storage = PixelBufferStorage(source)
                    let plain = try storage.rotated(clockwise: turn.turns).buffer
                    let pooled = try storage.rotated(clockwise: turn.turns, from: pool).buffer
                    XCTAssertFalse(plain === pooled)
                    XCTAssertEqual(CVPixelBufferGetWidth(pooled), CVPixelBufferGetWidth(plain))
                    XCTAssertEqual(CVPixelBufferGetHeight(pooled), CVPixelBufferGetHeight(plain))
                    XCTAssertEqual(
                        PixelBufferFixtures.contents(pooled), PixelBufferFixtures.contents(plain),
                        "格式 \(format)，第 \(round) 轮，转 \(turn.turns)：用池与不用池的结果应当逐字节相同")
                }
            }
        }
    }

    /// 回收的缓冲不带着上一帧的颜色标记：先转一幅标了 709 的，再转一幅标了 601 的，后者的结果是 601。
    func testPooledBufferDoesNotKeepThePreviousFramesAttachments() throws {
        let pool = RotationBufferPool()
        let format = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        var seen: [String] = []
        for round in 0..<8 {
            let matrix =
                round % 2 == 0 ? kCVImageBufferYCbCrMatrix_ITU_R_709_2 : kCVImageBufferYCbCrMatrix_ITU_R_601_4
            let source = try XCTUnwrap(
                PixelBufferFixtures.solid(width: 64, height: 32, format: format, shade: 0))
            CVBufferSetAttachment(source, kCVImageBufferYCbCrMatrixKey, matrix, .shouldPropagate)
            if round % 2 == 0 {
                // 只有偶数轮带这一项；奇数轮的结果里不该有它。
                CVBufferSetAttachment(
                    source, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2,
                    .shouldPropagate)
            }
            let turned = try PixelBufferStorage(source).rotated(clockwise: .one, from: pool).buffer
            let attachments = CVBufferCopyAttachments(turned, .shouldPropagate) as? [String: Any]
            XCTAssertEqual(attachments?[kCVImageBufferYCbCrMatrixKey as String] as? String, matrix as String)
            let primaries = attachments?[kCVImageBufferColorPrimariesKey as String] as? String
            XCTAssertEqual(primaries != nil, round % 2 == 0, "第 \(round) 轮：基色标记只该出现在带了它的那几轮")
            seen.append(primaries ?? "无")
        }
        XCTAssertEqual(Set(seen).count, 2)
    }

    /// 屏幕转向后尺寸变了：池跟着换，拿到的缓冲是新尺寸。
    func testPoolFollowsSizeChanges() throws {
        let pool = RotationBufferPool()
        let format = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        for (width, height) in [(48, 32), (32, 48), (64, 16), (48, 32)] {
            let source = try XCTUnwrap(
                PixelBufferFixtures.patterned(width: width, height: height, format: format, seed: width))
            let storage = PixelBufferStorage(source)
            let pooled = try storage.rotated(clockwise: .one, from: pool).buffer
            XCTAssertEqual(CVPixelBufferGetWidth(pooled), height)
            XCTAssertEqual(CVPixelBufferGetHeight(pooled), width)
            XCTAssertEqual(
                PixelBufferFixtures.contents(pooled),
                PixelBufferFixtures.contents(try storage.rotated(clockwise: .one).buffer))
        }
    }

    // MARK: 先缩小再转（编码器实际走的路）

    /// 内容区的尺寸：等比时贴住输出的一条边，另一条边按比例取偶数；拉伸时就是输出尺寸。
    func testContentSizeFitsTheOutput() {
        func size(_ uw: Int, _ uh: Int, _ ow: Int, _ oh: Int, _ scaling: VideoScaling) -> [Int] {
            let content = UprightPreparer.contentSize(
                uprightWidth: uw, uprightHeight: uh, outputWidth: ow, outputHeight: oh, scaling: scaling)
            return [content.width, content.height]
        }
        // 手机横过来的画面 2532×1170 放进 720p、1080p、亿连的 1904×672。
        XCTAssertEqual(size(2532, 1170, 1280, 720, .letterbox), [1280, 592])
        XCTAssertEqual(size(2532, 1170, 1920, 1080, .letterbox), [1920, 888])
        XCTAssertEqual(size(2532, 1170, 1904, 672, .letterbox), [1454, 672])
        // 竖着的画面放进横的输出：贴住上下。
        XCTAssertEqual(size(1170, 2532, 1280, 720, .letterbox), [332, 720])
        // 比例正好一样。
        XCTAssertEqual(size(2560, 1440, 1280, 720, .letterbox), [1280, 720])
        XCTAssertEqual(size(2532, 1170, 1280, 720, .stretch), [1280, 720])
    }

    /// 四个象限亮度各不相同的画面，缩小并转正之后：整幅是输出尺寸，内容居中、四个象限转到了该在的位置，
    /// 内容以外是黑的。每种情形连做三轮，后两轮拿到的是回收的缓冲。
    func testScaledUprightKeepsOrientation() throws {
        let formats: [OSType] = [kCVPixelFormatType_32BGRA, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
        // 原图象限的亮度：左上 40、右上 100、左下 160、右下 220。
        // 顺时针转 90° 后依次是（左上、右上、左下、右下）：160、40、220、100；180°：220、160、100、40；270°：100、220、40、160。
        let expected: [(QuarterTurns, [Int], [Int])] = [
            (.one, [0, 64, 1280, 592], [160, 40, 220, 100]),
            (.two, [474, 0, 332, 720], [220, 160, 100, 40]),
            (.three, [0, 64, 1280, 592], [100, 220, 40, 160]),
        ]
        for format in formats {
            let preparer = UprightPreparer(outputWidth: 1280, outputHeight: 720, scaling: .letterbox)
            for round in 0..<3 {
                for (turns, rect, shades) in expected {
                    let what = "格式 \(format)，转 \(turns)，第 \(round) 轮"
                    let source = try XCTUnwrap(
                        PixelBufferFixtures.quadrants(
                            width: 1170, height: 2532, format: format, shades: [40, 100, 160, 220]))
                    let upright = try preparer.upright(PixelBufferStorage(source), clockwise: turns).buffer
                    XCTAssertEqual(
                        [CVPixelBufferGetWidth(upright), CVPixelBufferGetHeight(upright)], [1280, 720], what)
                    let swapped = turns.swapsDimensions
                    let placed = UprightPreparer.contentRect(
                        uprightWidth: swapped ? 2532 : 1170, uprightHeight: swapped ? 1170 : 2532,
                        outputWidth: 1280, outputHeight: 720, scaling: .letterbox)
                    XCTAssertEqual([placed.x, placed.y, placed.width, placed.height], rect, what)
                    let seen = PixelBufferFixtures.quadrantShades(
                        upright, x: rect[0], y: rect[1], width: rect[2], height: rect[3])
                    for (index, shade) in shades.enumerated() {
                        XCTAssertLessThanOrEqual(
                            abs(seen[index] - shade), 3, "\(what)：第 \(index) 个象限应约为 \(shade)，实际 \(seen)")
                    }
                    // 内容以外：四条边各取一点，凡是落在内容外面的都该是黑的。
                    let probes = [(640, 2), (640, 717), (2, 360), (1277, 360)].filter { point in
                        point.0 < rect[0] || point.0 >= rect[0] + rect[2] || point.1 < rect[1]
                            || point.1 >= rect[1] + rect[3]
                    }
                    XCTAssertEqual(probes.count, 2, what)
                    for point in probes {
                        XCTAssertEqual(
                            PixelBufferFixtures.luma(upright, x: point.0, y: point.1), 0,
                            "\(what)：(\(point.0), \(point.1)) 在内容外面，应当是黑的")
                    }
                }
            }
        }
    }

    /// 内容区的大小变了（来源换了尺寸）之后，上一次内容留在黑边位置上的东西要被涂掉。
    func testBarsAreRepaintedWhenTheContentShrinks() throws {
        let format = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        let preparer = UprightPreparer(outputWidth: 1280, outputHeight: 720, scaling: .letterbox)
        for round in 0..<6 {
            // 偶数轮的内容铺满 1280×720（来源 1440×2560），奇数轮只占中间 1280×592。
            let size = round % 2 == 0 ? (1440, 2560) : (1170, 2532)
            let source = try XCTUnwrap(
                PixelBufferFixtures.solid(width: size.0, height: size.1, format: format, shade: 200))
            let upright = try preparer.upright(PixelBufferStorage(source), clockwise: .one).buffer
            let edge = PixelBufferFixtures.luma(upright, x: 640, y: 10)
            let middle = PixelBufferFixtures.luma(upright, x: 640, y: 360)
            XCTAssertLessThanOrEqual(abs(middle - 200), 3, "第 \(round) 轮")
            if round % 2 == 0 {
                XCTAssertLessThanOrEqual(abs(edge - 200), 3, "第 \(round) 轮：内容铺满，上边也是内容")
            } else {
                XCTAssertEqual(edge, 0, "第 \(round) 轮：上边是黑边")
            }
        }
    }

    /// 缩小过的画面带着来源的颜色标记，不带「像素宽高比 / 有效区域」这类会让编码器再缩一次的标记；
    /// 回收的缓冲不串上一帧的标记。
    func testScaledUprightCarriesColorAttachmentsOnly() throws {
        let preparer = UprightPreparer(outputWidth: 1280, outputHeight: 720, scaling: .letterbox)
        let format = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        for round in 0..<6 {
            let matrix =
                round % 2 == 0 ? kCVImageBufferYCbCrMatrix_ITU_R_709_2 : kCVImageBufferYCbCrMatrix_ITU_R_601_4
            let source = try XCTUnwrap(
                PixelBufferFixtures.solid(width: 1170, height: 2532, format: format, shade: 90))
            CVBufferSetAttachment(source, kCVImageBufferYCbCrMatrixKey, matrix, .shouldPropagate)
            let upright = try preparer.upright(PixelBufferStorage(source), clockwise: .one).buffer
            XCTAssertEqual([CVPixelBufferGetWidth(upright), CVPixelBufferGetHeight(upright)], [1280, 720])
            let attachments = CVBufferCopyAttachments(upright, .shouldPropagate) as? [String: Any]
            XCTAssertEqual(
                attachments?[kCVImageBufferYCbCrMatrixKey as String] as? String, matrix as String,
                "第 \(round) 轮")
            XCTAssertNil(attachments?[kCVImageBufferPixelAspectRatioKey as String], "第 \(round) 轮")
            XCTAssertNil(attachments?[kCVImageBufferCleanApertureKey as String], "第 \(round) 轮")
        }
    }

    /// 输出不比来源小的时候不先缩：整幅转，结果与直接转逐字节相同。
    func testUprightWithoutDownscalingMatchesPlainRotation() throws {
        let preparer = UprightPreparer(outputWidth: 1280, outputHeight: 720, scaling: .letterbox)
        let format = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        let source = try XCTUnwrap(
            PixelBufferFixtures.patterned(width: 48, height: 32, format: format, seed: 5))
        let storage = PixelBufferStorage(source)
        let upright = try preparer.upright(storage, clockwise: .one).buffer
        XCTAssertEqual(
            PixelBufferFixtures.contents(upright),
            PixelBufferFixtures.contents(try storage.rotated(clockwise: .one).buffer))
        XCTAssertTrue(try preparer.upright(storage, clockwise: .zero).buffer === source)
    }

    func testUnsupportedPixelFormatIsRejected() throws {
        let source = try XCTUnwrap(
            PixelBufferFixtures.solid(width: 4, height: 2, format: kCVPixelFormatType_422YpCbCr8, shade: 0))
        XCTAssertThrowsError(try PixelBufferStorage(source).rotated(clockwise: .one))
    }
}
#endif
