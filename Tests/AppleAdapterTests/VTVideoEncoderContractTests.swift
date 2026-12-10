#if canImport(VideoToolbox)
import AppleMedia
import CastLinkPorts
import CoreVideo
import Foundation
import PortContracts
import XCTest

/// VideoToolbox 编码器过视频编码契约，两种像素格式各一遍：BGRA，和手机录屏给的双平面 4:2:0。
final class VTVideoEncoderContractTests: XCTestCase {
    private static let formats: [OSType] = [
        kCVPixelFormatType_32BGRA, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
    ]

    private func run(_ clause: (VideoEncoderContract.Setup) async throws -> Void) async throws {
        for format in Self.formats {
            let setup = VideoEncoderContract.Setup(factory: VTVideoEncoderFactory()) {
                index, pts, width, height, rotation in
                let shade = UInt8(truncatingIfNeeded: 20 * index)
                guard
                    let buffer = PixelBufferFixtures.solid(
                        width: width, height: height, format: format, shade: shade)
                else { fatalError("建不出 \(width)×\(height) 的像素缓冲（格式 \(format)）") }
                return RawVideoFrame(
                    width: width, height: height, ptsNanos: pts, rotation: rotation,
                    pixels: PixelBufferStorage(buffer))
            }
            try await runningContractClause { try await clause(setup) }
        }
    }

    func testFirstOutputIsAnAnnexBKeyframe() async throws {
        try await run(VideoEncoderContract.firstOutputIsAnAnnexBKeyframe)
    }

    func testKeyframesCarryParameterSets() async throws {
        try await run(VideoEncoderContract.keyframesCarryParameterSets)
    }

    func testDeclaredSizeMatchesConfiguration() async throws {
        try await run(VideoEncoderContract.declaredSizeMatchesConfiguration)
    }

    func testForcedKeyframeTakesEffectOnThatFrame() async throws {
        try await run(VideoEncoderContract.forcedKeyframeTakesEffectOnThatFrame)
    }

    func testPreservesTimestampsAndOrder() async throws {
        try await run(VideoEncoderContract.preservesTimestampsAndOrder)
    }

    func testRespectsMaxKeyframeInterval() async throws {
        try await run(VideoEncoderContract.respectsMaxKeyframeInterval)
    }

    func testFinishIsFinalAndRepeatable() async throws {
        try await run(VideoEncoderContract.finishIsFinalAndRepeatable)
    }

    func testRejectsInvalidConfigurations() async throws {
        try await run(VideoEncoderContract.rejectsInvalidConfigurations)
    }

    func testRejectsForeignPixelStorage() async throws {
        try await run(VideoEncoderContract.rejectsForeignPixelStorage)
    }

    func testKeepsEncodingAfterBitrateChange() async throws {
        try await run(VideoEncoderContract.keepsEncodingAfterBitrateChange)
    }

    func testDroppedFramesReturnPromptly() async throws {
        try await run(VideoEncoderContract.droppedFramesReturnPromptly)
    }

    func testH264DeclaresNoReordering() async throws {
        try await run(VideoEncoderContract.h264DeclaresNoReordering)
    }

    func testH264DeclaresItsColour() async throws {
        try await run(VideoEncoderContract.h264DeclaresItsColour)
    }

    func testH264KeyframesStartWithTheSPS() async throws {
        try await run(VideoEncoderContract.h264KeyframesStartWithTheSPS)
    }

    func testH264ProfileIsTheConfiguredOne() async throws {
        try await run(VideoEncoderContract.h264ProfileIsTheConfiguredOne)
    }

    func testEncodesUnderABitrateCeiling() async throws {
        try await run(VideoEncoderContract.encodesUnderABitrateCeiling)
    }

    func testEveryClauseHasATest() {
        XCTAssertEqual(VideoEncoderContract.clauses.count, 16, "契约加了条款，这里要补对应的用例")
    }
}
#endif
