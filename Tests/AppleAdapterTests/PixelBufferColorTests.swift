#if canImport(VideoToolbox)
import AppleMedia
import CastLinkPorts
import CoreVideo
import XCTest

/// 送给编码器之前换颜色矩阵（`UprightPreparer` 带 `colorMatrix`）。
///
/// 为什么要有：实测已测车机接收端按 BT.601、视频范围显示才对色；而苹果的编码器拿到 BGRA
/// 按 BT.709 转、拿到全范围的画面原样编成全范围。所以交给编码器的画面一律先转成「双平面 4:2:0、视频范围、
/// 配置的矩阵」。
///
/// 期望的数值是 RGB(240, 0, 0) 这块红色在各种表示下的值，由 ffmpeg 独立算出（校准序列的红色条）：
/// - BT.601 视频范围：Y 78、Cb 92、Cr 233
/// - BT.709 视频范围：Y 60、Cb 104、Cr 233
/// - BT.709 全范围：Y 51、Cb 100、Cr 247
/// 容差 3：像素传输会话的取整和 ffmpeg 的差一两级。
final class PixelBufferColorTests: XCTestCase {
    private let red601 = [78, 92, 233]
    private let red709 = [60, 104, 233]
    private let videoRange = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    private let fullRange = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange

    private func assertClose(
        _ actual: [Int], _ expected: [Int], _ message: String = "", file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard actual.count == expected.count else {
            return XCTFail("读不出数值 \(actual) \(message)", file: file, line: line)
        }
        for (value, wanted) in zip(actual, expected) where abs(value - wanted) > 3 {
            return XCTFail("\(actual) 应约为 \(expected) \(message)", file: file, line: line)
        }
    }

    private func matrixTag(_ buffer: CVPixelBuffer) -> String? {
        CVBufferCopyAttachment(buffer, kCVImageBufferYCbCrMatrixKey, nil) as? String
    }

    private func tag(_ buffer: CVPixelBuffer, matrix: CFString, primaries: CFString? = nil) {
        CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, matrix, .shouldPropagate)
        CVBufferSetAttachment(
            buffer, kCVImageBufferColorPrimariesKey, primaries ?? kCVImageBufferColorPrimaries_ITU_R_709_2,
            .shouldPropagate)
        CVBufferSetAttachment(
            buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2,
            .shouldPropagate)
    }

    private func preparer(_ matrix: VideoColorMatrix, width: Int = 1904, height: Int = 672) -> UprightPreparer
    {
        UprightPreparer(outputWidth: width, outputHeight: height, scaling: .letterbox, colorMatrix: matrix)
    }

    /// BGRA 画面：按配置的矩阵转成视频范围的 4:2:0。交给编码器自己转的话它用 BT.709，接收端上红色 240 变 217。
    func testBGRAIsConvertedWithTheConfiguredMatrix() throws {
        let source = try XCTUnwrap(
            PixelBufferFixtures.solidBGRA(width: 1904, height: 672, red: 240, green: 0, blue: 0))
        for (matrix, expected, name) in [
            (VideoColorMatrix.bt601, red601, kCVImageBufferYCbCrMatrix_ITU_R_601_4),
            (.bt709, red709, kCVImageBufferYCbCrMatrix_ITU_R_709_2),
        ] {
            let prepared = try preparer(matrix).upright(PixelBufferStorage(source), clockwise: .zero).buffer
            XCTAssertEqual(CVPixelBufferGetPixelFormatType(prepared), videoRange)
            XCTAssertEqual([CVPixelBufferGetWidth(prepared), CVPixelBufferGetHeight(prepared)], [1904, 672])
            assertClose(PixelBufferFixtures.yCbCr(prepared, x: 952, y: 336), expected, "\(matrix)")
            XCTAssertEqual(matrixTag(prepared), name as String)
            XCTAssertTrue(UprightPreparer.conforms(prepared, to: matrix))
        }
    }

    /// ReplayKit 给的那一类：全范围、按 709 算。转成 601、视频范围。
    func testFullRange709IsConvertedTo601VideoRange() throws {
        let source = try XCTUnwrap(
            PixelBufferFixtures.solidYCbCr(
                width: 1904, height: 672, format: fullRange, luma: 51, cb: 100, cr: 247))
        tag(source, matrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        let prepared = try preparer(.bt601).upright(PixelBufferStorage(source), clockwise: .zero).buffer
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(prepared), videoRange)
        assertClose(PixelBufferFixtures.yCbCr(prepared, x: 952, y: 336), red601)
        XCTAssertEqual(matrixTag(prepared), kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String)
    }

    /// 配成 709 时矩阵不用换，但全范围仍然要变成视频范围：编码器对全范围的来源会编出全范围的码流。
    func testFullRangeBecomesVideoRangeEvenWhenTheMatrixAlreadyMatches() throws {
        let source = try XCTUnwrap(
            PixelBufferFixtures.solidYCbCr(
                width: 1904, height: 672, format: fullRange, luma: 51, cb: 100, cr: 247))
        tag(source, matrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        let prepared = try preparer(.bt709).upright(PixelBufferStorage(source), clockwise: .zero).buffer
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(prepared), videoRange)
        assertClose(PixelBufferFixtures.yCbCr(prepared, x: 952, y: 336), red709)
    }

    /// 全范围 → 视频范围：黑 0 → 16，白 255 → 235，中间灰 128 → 126。
    func testFullRangeGraysLandOnVideoRangeLevels() throws {
        for (shade, expected) in [(UInt8(0), 16), (128, 126), (255, 235)] {
            let source = try XCTUnwrap(
                PixelBufferFixtures.solidYCbCr(
                    width: 640, height: 360, format: fullRange, luma: shade, cb: 128, cr: 128))
            tag(source, matrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
            let prepared = try preparer(.bt601, width: 640, height: 360)
                .upright(PixelBufferStorage(source), clockwise: .zero).buffer
            assertClose(
                PixelBufferFixtures.yCbCr(prepared, x: 320, y: 180), [expected, 128, 128], "灰 \(shade)")
        }
    }

    func testVideoRange709IsConvertedTo601() throws {
        let source = try XCTUnwrap(
            PixelBufferFixtures.solidYCbCr(
                width: 1904, height: 672, format: videoRange, luma: 60, cb: 104, cr: 233))
        tag(source, matrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        let prepared = try preparer(.bt601).upright(PixelBufferStorage(source), clockwise: .zero).buffer
        assertClose(PixelBufferFixtures.yCbCr(prepared, x: 952, y: 336), red601)
        XCTAssertFalse(prepared === source)
    }

    /// 已经合乎要求的画面原样放过，不白过一趟；尺寸不同也放过（编码器自己缩，不动颜色）。
    func testConformingFramesPassThroughUntouched() throws {
        for size in [(1904, 672), (1280, 720)] {
            let source = try XCTUnwrap(
                PixelBufferFixtures.solidYCbCr(
                    width: size.0, height: size.1, format: videoRange, luma: 78, cb: 92, cr: 233))
            tag(source, matrix: kCVImageBufferYCbCrMatrix_ITU_R_601_4)
            XCTAssertTrue(UprightPreparer.conforms(source, to: .bt601))
            XCTAssertFalse(UprightPreparer.conforms(source, to: .bt709))
            let prepared = try preparer(.bt601).upright(PixelBufferStorage(source), clockwise: .zero).buffer
            XCTAssertTrue(prepared === source, "\(size)")
        }
    }

    /// 只换矩阵和数值范围，不做色域换算：来源的基色标着 P3 时，数值与标着 709 时一样，基色标记原样带过去。
    /// （在会话上连目标基色一起指定的话，实测同一块红会被换算成另一组数。）
    func testPrimariesAreCarriedOverNotConverted() throws {
        var results: [[Int]] = []
        for primaries in [kCVImageBufferColorPrimaries_ITU_R_709_2, kCVImageBufferColorPrimaries_P3_D65] {
            let source = try XCTUnwrap(
                PixelBufferFixtures.solidYCbCr(
                    width: 1904, height: 672, format: fullRange, luma: 51, cb: 100, cr: 247))
            tag(source, matrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2, primaries: primaries)
            let prepared = try preparer(.bt601).upright(PixelBufferStorage(source), clockwise: .zero).buffer
            results.append(PixelBufferFixtures.yCbCr(prepared, x: 952, y: 336))
            XCTAssertEqual(
                CVBufferCopyAttachment(prepared, kCVImageBufferColorPrimariesKey, nil) as? String,
                primaries as String)
        }
        XCTAssertEqual(results[0], results[1])
        assertClose(results[1], red601)
    }

    /// 手机竖屏的画面（带旋转量）：一趟里换矩阵、缩小，再转正摆进输出尺寸的画面，两边补视频范围的黑。
    func testRotatedPhoneFrameIsConvertedScaledAndFramed() throws {
        let rect = UprightPreparer.contentRect(
            uprightWidth: 2532, uprightHeight: 1170, outputWidth: 1904, outputHeight: 672, scaling: .letterbox
        )
        XCTAssertGreaterThan(rect.x, 100, "这个尺寸下左右应当有黑边")
        let bgra = try XCTUnwrap(
            PixelBufferFixtures.solidBGRA(width: 1170, height: 2532, red: 240, green: 0, blue: 0))
        let full = try XCTUnwrap(
            PixelBufferFixtures.solidYCbCr(
                width: 1170, height: 2532, format: fullRange, luma: 51, cb: 100, cr: 247))
        tag(full, matrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        for (source, name) in [(bgra, "BGRA"), (full, "全范围 709")] {
            for turns in [QuarterTurns.one, .three] {
                let prepared = try preparer(.bt601).upright(PixelBufferStorage(source), clockwise: turns)
                    .buffer
                XCTAssertEqual(CVPixelBufferGetPixelFormatType(prepared), videoRange)
                XCTAssertEqual(
                    [CVPixelBufferGetWidth(prepared), CVPixelBufferGetHeight(prepared)], [1904, 672])
                assertClose(PixelBufferFixtures.yCbCr(prepared, x: 952, y: 336), red601, "\(name) \(turns)")
                assertClose(
                    PixelBufferFixtures.yCbCr(prepared, x: rect.x + 8, y: 20), red601, "\(name) \(turns) 内容左上"
                )
                XCTAssertEqual(PixelBufferFixtures.yCbCr(prepared, x: 10, y: 336), [16, 128, 128], "左黑边")
                XCTAssertEqual(
                    PixelBufferFixtures.yCbCr(prepared, x: 1904 - 10, y: 336), [16, 128, 128], "右黑边")
                XCTAssertEqual(matrixTag(prepared), kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String)
            }
        }
    }

    /// 又要缩放又要换颜色时，数值与不缩放时一样。实测来源是全范围的 YCbCr 时，像素传输会话在一趟里做这两件事
    /// 会把矩阵换两遍（这块红得到 Y93 Cb81 Cr233），所以产品里分两趟做；这里把各种来源 × 两种目标矩阵都过一遍。
    func testScalingDoesNotChangeTheConvertedValues() throws {
        let sources: [(String, OSType, [UInt8], VideoColorMatrix)] = [
            ("全范围 709", fullRange, [51, 100, 247], .bt709),
            ("视频范围 709", videoRange, [60, 104, 233], .bt709),
            ("全范围 601", fullRange, [72, 88, 248], .bt601),
            ("视频范围 601", videoRange, [78, 92, 233], .bt601),
        ]
        for (name, format, values, matrix) in sources {
            for (target, expected) in [(VideoColorMatrix.bt601, red601), (.bt709, red709)] {
                for (size, turns) in [
                    ((2532, 1170), QuarterTurns.zero), ((1170, 2532), .one), ((640, 360), .zero),
                ] {
                    let source = try XCTUnwrap(
                        PixelBufferFixtures.solidYCbCr(
                            width: size.0, height: size.1, format: format, luma: values[0], cb: values[1],
                            cr: values[2]))
                    tag(
                        source,
                        matrix: matrix == .bt601
                            ? kCVImageBufferYCbCrMatrix_ITU_R_601_4 : kCVImageBufferYCbCrMatrix_ITU_R_709_2)
                    let prepared = try preparer(target).upright(PixelBufferStorage(source), clockwise: turns)
                        .buffer
                    if turns == .zero, format == videoRange, matrix == target {
                        // 已经合乎要求、又不用转：原样放过，缩放留给编码器。
                        XCTAssertTrue(prepared === source, "\(name) → \(target)，\(size)")
                        continue
                    }
                    XCTAssertEqual(
                        [CVPixelBufferGetWidth(prepared), CVPixelBufferGetHeight(prepared)], [1904, 672],
                        "\(name) → \(target)，\(size)")
                    assertClose(
                        PixelBufferFixtures.yCbCr(prepared, x: 952, y: 336), expected,
                        "\(name) → \(target)，来源 \(size) 转 \(turns)")
                    XCTAssertTrue(
                        UprightPreparer.conforms(prepared, to: target), "\(name) → \(target)，\(size)")
                }
            }
        }
    }

    /// 缩放时全范围 → 视频范围也只换一遍：黑 0 → 16，白 255 → 235。
    func testScaledFullRangeGraysLandOnVideoRangeLevels() throws {
        for target in [VideoColorMatrix.bt601, .bt709] {
            for (shade, expected) in [(UInt8(0), 16), (128, 126), (255, 235)] {
                let source = try XCTUnwrap(
                    PixelBufferFixtures.solidYCbCr(
                        width: 1170, height: 2532, format: fullRange, luma: shade, cb: 128, cr: 128))
                tag(source, matrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
                let prepared = try preparer(target).upright(PixelBufferStorage(source), clockwise: .one)
                    .buffer
                assertClose(
                    PixelBufferFixtures.yCbCr(prepared, x: 952, y: 336), [expected, 128, 128],
                    "灰 \(shade) → \(target)")
            }
        }
    }

    /// 不带旋转量、宽高比不同的画面：同样摆进输出尺寸、补黑。
    func testUnrotatedFrameOfAnotherShapeIsFramed() throws {
        let source = try XCTUnwrap(
            PixelBufferFixtures.solidBGRA(width: 1170, height: 2532, red: 240, green: 0, blue: 0))
        let prepared = try preparer(.bt601).upright(PixelBufferStorage(source), clockwise: .zero).buffer
        XCTAssertEqual([CVPixelBufferGetWidth(prepared), CVPixelBufferGetHeight(prepared)], [1904, 672])
        assertClose(PixelBufferFixtures.yCbCr(prepared, x: 952, y: 336), red601)
        XCTAssertEqual(PixelBufferFixtures.yCbCr(prepared, x: 100, y: 336), [16, 128, 128])
    }

    /// 来源的颜色中途变了（比如屏幕广播换了格式）：回收的缓冲不能带着上一帧的标记把这一帧转错。
    func testAlternatingSourcesDoNotLeakIntoEachOther() throws {
        let preparer = preparer(.bt601)
        let bgra = try XCTUnwrap(
            PixelBufferFixtures.solidBGRA(width: 1904, height: 672, red: 240, green: 0, blue: 0))
        let full = try XCTUnwrap(
            PixelBufferFixtures.solidYCbCr(
                width: 1904, height: 672, format: fullRange, luma: 51, cb: 100, cr: 247))
        tag(full, matrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        let video = try XCTUnwrap(
            PixelBufferFixtures.solidYCbCr(
                width: 1904, height: 672, format: videoRange, luma: 60, cb: 104, cr: 233))
        tag(video, matrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        for round in 0..<9 {
            let source = [bgra, full, video][round % 3]
            let prepared = try preparer.upright(PixelBufferStorage(source), clockwise: .zero).buffer
            assertClose(PixelBufferFixtures.yCbCr(prepared, x: 952, y: 336), red601, "第 \(round) 轮")
            XCTAssertEqual(matrixTag(prepared), kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String)
        }
    }

    private func encodeOneFrame(_ source: CVPixelBuffer, _ matrix: VideoColorMatrix) async throws -> Data {
        let encoder = try await VTVideoEncoderFactory().makeEncoder(
            VideoEncoderConfiguration(
                codec: .h264, width: 1280, height: 720, fps: 30, bitrate: 4_000_000, maxKeyframeInterval: 60,
                colorMatrix: matrix))
        XCTAssertEqual(encoder.configuration.colorMatrix, matrix)
        let frame = RawVideoFrame(
            width: CVPixelBufferGetWidth(source), height: CVPixelBufferGetHeight(source), ptsNanos: 0,
            rotation: .zero, pixels: PixelBufferStorage(source))
        let output = try await encoder.encode(frame, forceKeyframe: false)
        await encoder.finish()
        return try XCTUnwrap(output).annexB
    }

    /// 编码器确实按配置的矩阵换了颜色（配置默认 601）：
    /// - 同一幅 BGRA，配 601 与配 709 编出来的码流不同；
    /// - 配 601 编 BGRA，与「先用 `UprightPreparer` 换成 601、再交给编码器」逐字节相同（后者是合乎要求的画面，
    ///   编码器原样放过）；配 709 同理。编码器要是不理这个配置，或者换成了别的矩阵，这里就对不上。
    /// 码流解出来的颜色本身通过编码落盘后再解码核对。
    func testEncoderAppliesTheConfiguredMatrix() async throws {
        XCTAssertEqual(
            VideoEncoderConfiguration(
                codec: .h264, width: 1280, height: 720, fps: 30, bitrate: 4_000_000, maxKeyframeInterval: 60
            ).colorMatrix, .bt601)
        let source = try XCTUnwrap(
            PixelBufferFixtures.solidBGRA(width: 1280, height: 720, red: 240, green: 0, blue: 0))
        var outputs: [Data] = []
        for matrix in [VideoColorMatrix.bt601, .bt709] {
            let direct = try await encodeOneFrame(source, matrix)
            let prepared = try preparer(matrix, width: 1280, height: 720)
                .upright(PixelBufferStorage(source), clockwise: .zero).buffer
            XCTAssertTrue(UprightPreparer.conforms(prepared, to: matrix))
            let viaPreparer = try await encodeOneFrame(prepared, matrix)
            XCTAssertEqual(direct, viaPreparer, "配 \(matrix)：编码器换出来的颜色应与 UprightPreparer 的一致")
            outputs.append(direct)
        }
        XCTAssertNotEqual(outputs[0], outputs[1], "两种矩阵编出来的码流应当不同")
    }
}
#endif
