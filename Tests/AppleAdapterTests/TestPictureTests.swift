#if canImport(VideoToolbox)
import AppleMedia
import CastLinkPorts
import CoreVideo
import Foundation
import PortContracts
import XCTest

/// 调试用的测试画面（`TestPicture`）：画得出来、画的是说好的样子，手机上那个真编码器收它、照配置的尺寸出。
final class TestPictureTests: XCTestCase {
    /// 读一个像素，交回 [红, 绿, 蓝]。
    private func colour(at x: Int, _ y: Int, in frame: RawVideoFrame) throws -> [UInt8] {
        let buffer = try XCTUnwrap(frame.pixels as? PixelBufferStorage).buffer
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer))
        let offset = y * CVPixelBufferGetBytesPerRow(buffer) + x * 4
        let pixel = base.load(fromByteOffset: offset, as: UInt32.self)
        return [UInt8(pixel >> 16 & 0xFF), UInt8(pixel >> 8 & 0xFF), UInt8(pixel & 0xFF)]
    }

    /// 尺寸是要的那个；彩条从左到右是白、黄、青、绿、品红、红、蓝、黑；四个角各是各的颜色。
    func testItIsDrawnAtTheAskedSizeWithTheBarsAndCornersInPlace() throws {
        let (width, height) = (1904, 672)
        // 第 60 帧：竖条走到了中间偏左，不压在下面取样的那几列上。
        let frame = try XCTUnwrap(TestPicture.frame(width: width, height: height, index: 60, ptsNanos: 0))
        let buffer = try XCTUnwrap(frame.pixels as? PixelBufferStorage).buffer
        XCTAssertEqual([CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer)], [width, height])
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(buffer), kCVPixelFormatType_32BGRA)

        let stripe = TestPicture.movingStripe(width: width, index: 60)
        let expected: [[UInt8]] = [
            [255, 255, 255], [255, 255, 0], [0, 255, 255], [0, 255, 0], [255, 0, 255], [255, 0, 0],
            [0, 0, 255], [0, 0, 0],
        ]
        for (bar, wanted) in expected.enumerated() {
            let x = width * bar / 8 + width / 16
            XCTAssertFalse(stripe.contains(x), "取样的列不该正好是竖条")
            XCTAssertEqual(try colour(at: x, height / 2, in: frame), wanted, "第 \(bar + 1) 条")
        }
        let inset = TestPicture.cornerSize(width: width, height: height) / 2
        XCTAssertEqual(try colour(at: inset, inset, in: frame), [255, 0, 0], "左上红")
        XCTAssertEqual(try colour(at: width - inset, inset, in: frame), [0, 255, 0], "右上绿")
        XCTAssertEqual(try colour(at: inset, height - inset, in: frame), [0, 0, 255], "左下蓝")
        XCTAssertEqual(try colour(at: width - inset, height - inset, in: frame), [255, 255, 0], "右下黄")
    }

    /// 竖条每帧往右走：这一帧竖条所在的列是白的，下一帧它挪走了、那里露出原来的颜色。
    func testTheStripeMoves() throws {
        let (width, height) = (1280, 720)
        let first = TestPicture.movingStripe(width: width, index: 30)
        let second = TestPicture.movingStripe(width: width, index: 60)
        XCTAssertFalse(first.overlaps(second))
        let x = first.lowerBound + 1
        let at30 = try XCTUnwrap(TestPicture.frame(width: width, height: height, index: 30, ptsNanos: 0))
        let at60 = try XCTUnwrap(TestPicture.frame(width: width, height: height, index: 60, ptsNanos: 0))
        XCTAssertEqual(try colour(at: x, height / 2, in: at30), [255, 255, 255])
        XCTAssertNotEqual(try colour(at: x, height / 2, in: at60), [255, 255, 255])
        // 走到头从左边再来，永远在画面里。
        for index in [0, 1, 119, 120, 121, 5000] {
            let stripe = TestPicture.movingStripe(width: width, index: index)
            XCTAssertTrue(stripe.lowerBound >= 0 && stripe.upperBound <= width && !stripe.isEmpty)
        }
    }

    /// 太小的尺寸不画。
    func testItRefusesSizesTooSmallToDraw() {
        XCTAssertNil(TestPicture.frame(width: 8, height: 8, index: 0, ptsNanos: 0))
    }

    /// 真编码器收这幅画：第一帧是带参数集的关键帧，参数集里写的尺寸就是配置的尺寸——亿连车机的首帧校验
    /// 看的就是它。两种车机屏区各一遍。
    func testTheRealEncoderTakesItAndDeclaresTheAskedSize() async throws {
        let setup = VideoEncoderContract.Setup(factory: VTVideoEncoderFactory()) {
            index, pts, width, height, _ in
            guard let frame = TestPicture.frame(width: width, height: height, index: index, ptsNanos: pts)
            else { fatalError("画不出 \(width)×\(height) 的测试画面") }
            return frame
        }
        try await runningContractClause {
            try await VideoEncoderContract.firstOutputIsAnAnnexBKeyframe(setup)
            try await VideoEncoderContract.keyframesCarryParameterSets(setup)
            try await VideoEncoderContract.declaredSizeMatchesConfiguration(setup)
            try await VideoEncoderContract.forcedKeyframeTakesEffectOnThatFrame(setup)
        }
    }

    /// 连着编两秒的测试画面（1904×672、每秒 30 帧、基线档——测试画面源给亿连车机用的那一套）：每一帧都
    /// 编得出来，没有被码控丢掉的。
    func testTwoSecondsOfItEncodeWithoutAFrameLost() async throws {
        let configuration = VideoEncoderConfiguration(
            codec: .h264, width: 1904, height: 672, fps: 30, bitrate: 1904 * 672 * 30 / 10,
            maxKeyframeInterval: 60, h264Profile: .baseline)
        let encoder = try await VTVideoEncoderFactory().makeEncoder(configuration)
        var produced = 0
        var keyframes = 0
        for index in 0..<60 {
            let pts = Int64(index) * 1_000_000_000 / 30
            let frame = try XCTUnwrap(
                TestPicture.frame(width: 1904, height: 672, index: index, ptsNanos: pts))
            if let encoded = try await encoder.encode(frame, forceKeyframe: false) {
                produced += 1
                if encoded.keyframe { keyframes += 1 }
                XCTAssertFalse(encoded.annexB.isEmpty)
            }
        }
        await encoder.finish()
        XCTAssertEqual(produced, 60)
        XCTAssertGreaterThanOrEqual(keyframes, 1)
    }
}
#endif
