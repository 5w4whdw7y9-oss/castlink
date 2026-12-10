import CastLinkCore
import CastLinkPorts
import EasyConnProtocol
import PortContracts
import Simulation
import VideoFraming
import XCTest

private func synthetic(_ codec: VideoCodec) -> VideoEncoderContract.Setup {
    VideoEncoderContract.Setup(factory: SyntheticVideoEncoderFactory(), codec: codec) {
        index, pts, width, height, rotation in
        RawVideoFrame(
            width: width, height: height, ptsNanos: pts, rotation: rotation,
            pixels: SyntheticPixels(frameIndex: index))
    }
}

/// 合成编码器过视频编码契约（H.264 与 H.265 各一遍），外加仿真专属的行为。
final class SyntheticVideoEncoderContractTests: XCTestCase {
    private let codecs: [VideoCodec] = [.h264, .h265]

    func testFirstOutputIsAnAnnexBKeyframe() async throws {
        for codec in codecs { try await VideoEncoderContract.firstOutputIsAnAnnexBKeyframe(synthetic(codec)) }
    }

    func testKeyframesCarryParameterSets() async throws {
        for codec in codecs { try await VideoEncoderContract.keyframesCarryParameterSets(synthetic(codec)) }
    }

    func testDeclaredSizeMatchesConfiguration() async throws {
        try await VideoEncoderContract.declaredSizeMatchesConfiguration(synthetic(.h264))
    }

    func testForcedKeyframeTakesEffectOnThatFrame() async throws {
        for codec in codecs {
            try await VideoEncoderContract.forcedKeyframeTakesEffectOnThatFrame(synthetic(codec))
        }
    }

    func testPreservesTimestampsAndOrder() async throws {
        for codec in codecs { try await VideoEncoderContract.preservesTimestampsAndOrder(synthetic(codec)) }
    }

    func testRespectsMaxKeyframeInterval() async throws {
        for codec in codecs { try await VideoEncoderContract.respectsMaxKeyframeInterval(synthetic(codec)) }
    }

    func testFinishIsFinalAndRepeatable() async throws {
        for codec in codecs { try await VideoEncoderContract.finishIsFinalAndRepeatable(synthetic(codec)) }
    }

    func testRejectsInvalidConfigurations() async throws {
        for codec in codecs { try await VideoEncoderContract.rejectsInvalidConfigurations(synthetic(codec)) }
    }

    func testRejectsUnsupportedCodec() async throws {
        var setup = synthetic(.h264)
        setup.factory = SyntheticVideoEncoderFactory(supportedCodecs: [.h264])
        try await VideoEncoderContract.rejectsInvalidConfigurations(setup)
    }

    func testRejectsForeignPixelStorage() async throws {
        for codec in codecs { try await VideoEncoderContract.rejectsForeignPixelStorage(synthetic(codec)) }
    }

    func testKeepsEncodingAfterBitrateChange() async throws {
        for codec in codecs {
            try await VideoEncoderContract.keepsEncodingAfterBitrateChange(synthetic(codec))
        }
    }

    func testDroppedFramesReturnPromptly() async throws {
        for codec in codecs { try await VideoEncoderContract.droppedFramesReturnPromptly(synthetic(codec)) }
    }

    func testH264DeclaresNoReordering() async throws {
        for codec in codecs { try await VideoEncoderContract.h264DeclaresNoReordering(synthetic(codec)) }
    }

    func testH264DeclaresItsColour() async throws {
        for codec in codecs { try await VideoEncoderContract.h264DeclaresItsColour(synthetic(codec)) }
    }

    func testH264KeyframesStartWithTheSPS() async throws {
        for codec in codecs { try await VideoEncoderContract.h264KeyframesStartWithTheSPS(synthetic(codec)) }
    }

    func testH264ProfileIsTheConfiguredOne() async throws {
        for codec in codecs { try await VideoEncoderContract.h264ProfileIsTheConfiguredOne(synthetic(codec)) }
    }

    func testEncodesUnderABitrateCeiling() async throws {
        for codec in codecs { try await VideoEncoderContract.encodesUnderABitrateCeiling(synthetic(codec)) }
    }

    func testClauseTableRunsEveryClause() async throws {
        XCTAssertEqual(VideoEncoderContract.clauses.count, 16)
        for clause in VideoEncoderContract.clauses {
            do {
                try await clause.run(synthetic(.h264))
            } catch {
                XCTFail("条款「\(clause.name)」：\(error)")
            }
        }
    }

    // MARK: 仿真专属

    private func makeEncoder(
        _ factory: SyntheticVideoEncoderFactory = SyntheticVideoEncoderFactory(),
        codec: VideoCodec = .h264, width: Int = 1904, height: Int = 672, maxKeyframeInterval: Int = 60
    ) async throws -> SyntheticVideoEncoder {
        let encoder = try await factory.makeEncoder(
            VideoEncoderConfiguration(
                codec: codec, width: width, height: height, fps: 30, bitrate: 4_000_000,
                maxKeyframeInterval: maxKeyframeInterval))
        return try XCTUnwrap(encoder as? SyntheticVideoEncoder)
    }

    /// 编一帧并要求有输出。
    private func encoded(
        _ encoder: SyntheticVideoEncoder, _ picture: RawVideoFrame, force: Bool,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws -> VideoFrame {
        let output = try await encoder.encode(picture, forceKeyframe: force)
        return try XCTUnwrap(output, "这一帧应有输出", file: file, line: line)
    }

    private func picture(_ index: Int, pts: Int64? = nil) -> RawVideoFrame {
        RawVideoFrame(
            width: 1170, height: 2532, ptsNanos: pts ?? Int64(index) * 33_333_333, rotation: .zero,
            pixels: SyntheticPixels(frameIndex: index))
    }

    func testEveryFrameCarriesItsTag() async throws {
        for codec in codecs {
            let encoder = try await makeEncoder(codec: codec)
            for index in [0, 1, 7, 123_456] {
                let pts = Int64(index) * 1_000 + 5
                let frame = try await encoded(encoder, picture(index, pts: pts), force: index == 7)
                XCTAssertEqual(
                    SyntheticVideoEncoder.tag(of: frame),
                    SyntheticFrameTag(frameIndex: index, ptsNanos: pts), "\(codec) 第 \(index) 帧")
            }
        }
        let foreign = VideoFrame(
            codec: .h264, annexB: Data([0, 0, 0, 1, 0x65, 0x88]), ptsNanos: 0, keyframe: true)
        XCTAssertNil(SyntheticVideoEncoder.tag(of: foreign), "不是合成编码器产出的帧读不出标记")
    }

    /// 码率封顶的合法范围：不封顶、正好等于平均码率、更高的都行；比平均码率低就拒绝。封顶原样留在配置里。
    func testTheBitrateCeilingMustNotBeBelowTheAverage() async throws {
        func configuration(_ ceiling: Int?) -> VideoEncoderConfiguration {
            VideoEncoderConfiguration(
                codec: .h264, width: 1904, height: 672, fps: 30, bitrate: 4_000_000, maxKeyframeInterval: 60,
                bitrateCeilingPercent: ceiling)
        }
        XCTAssertNil(
            VideoEncoderConfiguration(
                codec: .h264, width: 1904, height: 672, fps: 30, bitrate: 4_000_000, maxKeyframeInterval: 60
            ).bitrateCeilingPercent, "不给就是不封顶")
        for ceiling in [nil, 100, 150, 1000] as [Int?] {
            let encoder = try await SyntheticVideoEncoderFactory().makeEncoder(configuration(ceiling))
            XCTAssertEqual(encoder.configuration.bitrateCeilingPercent, ceiling)
        }
        // 封顶折成比特：平均码率的百分之多少；码率变了按新码率算；不封顶没有这个数。
        XCTAssertEqual(configuration(150).bitrateCeiling(atBitrate: 4_000_000), 6_000_000)
        XCTAssertEqual(configuration(150).bitrateCeiling(atBitrate: 5_757_696), 8_636_544)
        XCTAssertEqual(configuration(100).bitrateCeiling(atBitrate: 4_000_000), 4_000_000)
        XCTAssertEqual(configuration(225).bitrateCeiling(atBitrate: 2_000_000), 4_500_000)
        XCTAssertNil(configuration(nil).bitrateCeiling(atBitrate: 4_000_000))
        for ceiling in [99, 1, 0, -150] {
            do {
                _ = try await SyntheticVideoEncoderFactory().makeEncoder(configuration(ceiling))
                XCTFail("封顶 \(ceiling)% 不该被接受")
            } catch let error as VideoEncoderError {
                guard case .unsupportedConfiguration = error else {
                    return XCTFail("封顶 \(ceiling)% 应报配置不被接受，实际 \(error)")
                }
            }
        }
    }

    /// 合成的关键帧可通过首帧尺寸校验（按宏块数 × 16 比对协商尺寸）。
    func testKeyframePassesTheCarFirstFrameCheck() async throws {
        let encoder = try await makeEncoder(width: 1904, height: 672)
        let keyframe = try await encoded(encoder, picture(0), force: false)
        XCTAssertTrue(
            EasyConnFirstFrameCheck.accepts(
                firstFrame: keyframe.annexB, repliedWidth: 1904, repliedHeight: 672))
    }

    /// 合成码流拼起来，现成的访问单元切分器能按帧切回来：结构是合法的，不只是自己人认得。
    func testStreamSplitsBackIntoTheSameAccessUnits() async throws {
        let encoder = try await makeEncoder(maxKeyframeInterval: 4)
        var frames: [VideoFrame] = []
        for index in 0..<9 {
            frames.append(try await encoded(encoder, picture(index), force: false))
        }
        var splitter = H264AccessUnitSplitter()
        var units = splitter.append(frames.reduce(Data()) { $0 + $1.annexB })
        units += splitter.finish()
        XCTAssertEqual(units.map(\.annexB), frames.map(\.annexB))
        XCTAssertEqual(units.map(\.isKeyframe), frames.map(\.keyframe))
        XCTAssertEqual(frames.map(\.keyframe), [true, false, false, false, true, false, false, false, true])
        XCTAssertFalse(units.contains(where: \.hasBSlice), "不应有 B 片")
        for frame in frames {
            let summary = try NALInspector.summarize(frame.annexB, codec: .h264)
            XCTAssertEqual(summary.isRandomAccess, frame.keyframe)
            XCTAssertEqual(summary.parameterSets.count, frame.keyframe ? 2 : 0)
        }
    }

    func testHEVCStreamHasTheRightNALStructure() async throws {
        let encoder = try await makeEncoder(codec: .h265)
        let keyframe = try await encoded(encoder, picture(0), force: false)
        let delta = try await encoded(encoder, picture(1), force: false)
        let keySummary = try NALInspector.summarize(keyframe.annexB, codec: .h265)
        XCTAssertTrue(keySummary.isRandomAccess)
        XCTAssertTrue(ParameterSetCache.isComplete(keySummary.parameterSets, codec: .h265))
        let deltaSummary = try NALInspector.summarize(delta.annexB, codec: .h265)
        XCTAssertTrue(deltaSummary.hasVCL)
        XCTAssertFalse(deltaSummary.isRandomAccess)
        XCTAssertTrue(deltaSummary.parameterSets.isEmpty)
    }

    func testScriptedDropAndFailureAffectOneFrameEach() async throws {
        let encoder = try await makeEncoder()
        _ = try await encoder.encode(picture(0), forceKeyframe: false)
        encoder.injectFault(.drop)
        encoder.injectFault(.fail("模拟失败"))

        let dropped = try await encoder.encode(picture(1), forceKeyframe: false)
        XCTAssertNil(dropped, "按码控丢帧返回 nil")
        do {
            _ = try await encoder.encode(picture(2), forceKeyframe: false)
            XCTFail("脚本化的失败应抛错")
        } catch let error as VideoEncoderError {
            XCTAssertEqual(error, .failed("模拟失败"))
        }
        let next = try await encoded(encoder, picture(3), force: false)
        XCTAssertFalse(next.keyframe, "丢帧与失败不打乱关键帧节拍")
        XCTAssertEqual(encoder.encodeCallCount, 4)
    }

    func testInvalidatedSessionKeepsFailingUntilRebuilt() async throws {
        let factory = SyntheticVideoEncoderFactory()
        let encoder = try await makeEncoder(factory)
        _ = try await encoder.encode(picture(0), forceKeyframe: false)
        encoder.invalidate()
        for index in 1...2 {
            do {
                _ = try await encoder.encode(picture(index), forceKeyframe: false)
                XCTFail("会话失效后应一直抛错")
            } catch let error as VideoEncoderError {
                XCTAssertEqual(error, .sessionInvalidated)
            }
        }
        let rebuilt = try await makeEncoder(factory)
        let first = try await encoded(rebuilt, picture(3), force: false)
        XCTAssertTrue(first.keyframe, "新编码器的首帧是关键帧")
        XCTAssertEqual(factory.encoders.count, 2)
    }

    func testFactoryRecordsEncodersAndScriptedMakeFailures() async throws {
        let factory = SyntheticVideoEncoderFactory(supportedCodecs: [.h264])
        XCTAssertEqual(factory.supportedCodecs, [.h264])
        factory.failNextMake(with: .failed("开不起来"))
        do {
            _ = try await makeEncoder(factory)
            XCTFail("脚本化的开会话失败应抛错")
        } catch let error as VideoEncoderError {
            XCTAssertEqual(error, .failed("开不起来"))
        }
        XCTAssertTrue(factory.encoders.isEmpty)

        let encoder = try await makeEncoder(factory, width: 1280, height: 720)
        XCTAssertEqual(factory.encoders.count, 1)
        XCTAssertEqual(encoder.configuration.width, 1280)
        _ = try await encoder.encode(picture(0), forceKeyframe: false)
        _ = try await encoder.encode(picture(1), forceKeyframe: true)
        await encoder.setBitrate(2_000_000)
        XCTAssertEqual(encoder.forcedKeyframes, [1])
        XCTAssertEqual(encoder.bitrates, [2_000_000])
        XCTAssertFalse(encoder.isFinished)
        await encoder.finish()
        XCTAssertTrue(encoder.isFinished)
    }

    func testSyntheticCaptureNumbersFramesAndEnds() async throws {
        let capture = SyntheticScreenCapture(width: 1170, height: 2532)
        XCTAssertEqual(capture.emit(ptsNanos: 10), 0)
        XCTAssertEqual(capture.emit(ptsNanos: 20, rotation: .one), 1)
        capture.finish()
        var frames: [RawVideoFrame] = []
        for await frame in capture.frames { frames.append(frame) }
        XCTAssertEqual(frames.map(\.ptsNanos), [10, 20])
        XCTAssertEqual(frames.map(\.rotation), [.zero, .one])
        XCTAssertEqual(frames.map { ($0.pixels as? SyntheticPixels)?.frameIndex }, [0, 1])
        XCTAssertEqual(frames.map(\.width), [1170, 1170])
    }

    func testSyntheticCaptureCanKeepOnlyTheLatestFrame() async throws {
        let capture = SyntheticScreenCapture(keepsOnlyLatest: true)
        for index in 0..<5 { capture.emit(ptsNanos: Int64(index)) }
        capture.finish()
        var frames: [RawVideoFrame] = []
        for await frame in capture.frames { frames.append(frame) }
        XCTAssertEqual(frames.map(\.ptsNanos), [4], "没人消费时只剩最新一帧")
    }

    func testQuarterTurnsKnowWhenDimensionsSwap() {
        XCTAssertEqual(QuarterTurns.allCases.map(\.swapsDimensions), [false, true, false, true])
    }
}
