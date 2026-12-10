import CastLinkCore
import CastLinkPorts
import PortContracts
import Simulation
import VideoFraming
import XCTest

/// 契约得抓得住错：把合成编码器包一层、逐个犯真实编码路径上会犯的错，对应条款必须判违约。
final class VideoEncoderContractTeethTests: XCTestCase {
    /// 一处可配置的缺陷。
    private struct Defect: Sendable {
        /// 开编码器前改写配置（如把尺寸取整到宏块边界）。
        var reconfigure: @Sendable (VideoEncoderConfiguration) -> VideoEncoderConfiguration = { $0 }
        /// 改写调用方的强制关键帧标志。
        var force: @Sendable (Bool) -> Bool = { $0 }
        /// 改写输出帧。第二个参数是这是第几帧输出（从 0 起）。
        var rewrite: @Sendable (VideoFrame, Int) -> VideoFrame = { frame, _ in frame }
        var acceptsAnyConfiguration = false
        var acceptsAnyPixels = false
        var encodesAfterFinish = false
        /// 每隔一帧丢一帧。
        var dropsEveryOtherFrame = false
        /// 丢帧之前先干等这么久（毫秒）。
        var stallBeforeDropMillis: UInt64 = 0
        /// 这些档次开不起来（`makeEncoder` 抛 `unsupportedConfiguration`）。
        var refusedProfiles: [H264Profile] = []
        /// 带码率封顶的配置开不起来。
        var refusesBitrateCeilings = false
        /// 带码率封顶时，每三帧只出一帧。
        var starvesUnderACeiling = false
    }

    private final class DefectiveFactory: VideoEncoderFactory, @unchecked Sendable {
        let inner = SyntheticVideoEncoderFactory()
        let defect: Defect
        var supportedCodecs: [VideoCodec] { inner.supportedCodecs }

        init(_ defect: Defect) { self.defect = defect }

        func makeEncoder(_ configuration: VideoEncoderConfiguration) async throws -> any VideoEncoder {
            if defect.refusedProfiles.contains(configuration.h264Profile) {
                throw VideoEncoderError.unsupportedConfiguration("开不了 \(configuration.h264Profile)")
            }
            if defect.refusesBitrateCeilings, configuration.bitrateCeilingPercent != nil {
                throw VideoEncoderError.unsupportedConfiguration("不认码率封顶")
            }
            var actual = defect.reconfigure(configuration)
            if defect.acceptsAnyConfiguration {
                actual.width = max(2, abs(actual.width) / 2 * 2)
                actual.height = max(2, abs(actual.height) / 2 * 2)
                actual.fps = max(1, actual.fps)
                actual.bitrate = max(1, actual.bitrate)
                actual.maxKeyframeInterval = max(1, actual.maxKeyframeInterval)
            }
            return DefectiveEncoder(
                inner: try await inner.makeEncoder(actual), configuration: configuration, defect: defect)
        }
    }

    private final class DefectiveEncoder: VideoEncoder, @unchecked Sendable {
        let inner: any VideoEncoder
        let configuration: VideoEncoderConfiguration
        let defect: Defect
        private let lock = NSLock()
        private var outputs = 0
        private var calls = 0

        init(inner: any VideoEncoder, configuration: VideoEncoderConfiguration, defect: Defect) {
            self.inner = inner
            self.configuration = configuration
            self.defect = defect
        }

        func encode(_ frame: RawVideoFrame, forceKeyframe: Bool) async throws -> VideoFrame? {
            let call = lock.withLock {
                defer { calls += 1 }
                return calls
            }
            if defect.dropsEveryOtherFrame, call % 2 == 1 {
                try? await Task.sleep(nanoseconds: defect.stallBeforeDropMillis * 1_000_000)
                return nil
            }
            if defect.starvesUnderACeiling, configuration.bitrateCeilingPercent != nil, call % 3 != 0 {
                return nil
            }
            var input = frame
            if defect.acceptsAnyPixels, !(frame.pixels is SyntheticPixels) {
                input = RawVideoFrame(
                    width: frame.width, height: frame.height, ptsNanos: frame.ptsNanos,
                    rotation: frame.rotation, pixels: SyntheticPixels(frameIndex: 0))
            }
            guard let output = try await inner.encode(input, forceKeyframe: defect.force(forceKeyframe))
            else {
                return nil
            }
            let index = lock.withLock {
                defer { outputs += 1 }
                return outputs
            }
            return defect.rewrite(output, index)
        }

        func setBitrate(_ bitsPerSecond: Int) async { await inner.setBitrate(bitsPerSecond) }

        func finish() async {
            if !defect.encodesAfterFinish { await inner.finish() }
        }
    }

    private func setup(_ defect: Defect) -> VideoEncoderContract.Setup {
        VideoEncoderContract.Setup(factory: DefectiveFactory(defect)) { index, pts, width, height, rotation in
            RawVideoFrame(
                width: width, height: height, ptsNanos: pts, rotation: rotation,
                pixels: SyntheticPixels(frameIndex: index))
        }
    }

    private func assertViolates(
        _ clause: (VideoEncoderContract.Setup) async throws -> Void, _ defect: Defect,
        file: StaticString = #filePath, line: UInt = #line
    ) async {
        do {
            try await clause(setup(defect))
            XCTFail("这个有缺陷的编码器本该被判违约", file: file, line: line)
        } catch is ContractViolation {
        } catch {
            XCTFail("应抛 ContractViolation，实际 \(error)", file: file, line: line)
        }
    }

    /// 只留下片，去掉参数集。
    private static func strippingParameterSets(_ frame: VideoFrame) -> VideoFrame {
        guard let units = try? AnnexB.units(in: frame.annexB) else { return frame }
        let slices = units.filter { NALInspector.parameterSetRank($0, codec: frame.codec) == nil }
        return VideoFrame(
            codec: frame.codec, annexB: NALInspector.annexB(slices), ptsNanos: frame.ptsNanos,
            keyframe: frame.keyframe)
    }

    /// 模拟开流时参数集单独下发、后续关键帧不自带参数集的码流：晚加入的解码端起不了解。
    func testKeyframeWithoutParameterSetsIsCaught() async {
        var defect = Defect()
        defect.rewrite = { frame, index in index == 0 ? frame : Self.strippingParameterSets(frame) }
        await assertViolates(VideoEncoderContract.keyframesCarryParameterSets, defect)
    }

    /// 编码尺寸被取到宏块边界却没声明裁剪：854×480 出成 864×480。这正是真车首帧校验会拦下的那种码流。
    func testSizeRoundedUpToMacroblocksIsCaught() async {
        var defect = Defect()
        defect.reconfigure = { configuration in
            var rounded = configuration
            rounded.width = (configuration.width + 15) / 16 * 16
            rounded.height = (configuration.height + 15) / 16 * 16
            return rounded
        }
        await assertViolates(VideoEncoderContract.declaredSizeMatchesConfiguration, defect)
    }

    func testIgnoredForceKeyframeIsCaught() async {
        var defect = Defect()
        defect.force = { _ in false }
        await assertViolates(VideoEncoderContract.forcedKeyframeTakesEffectOnThatFrame, defect)
        await assertViolates(VideoEncoderContract.keyframesCarryParameterSets, defect)
    }

    func testFirstOutputNotAKeyframeIsCaught() async {
        var defect = Defect()
        defect.rewrite = { frame, _ in
            VideoFrame(
                codec: frame.codec, annexB: Self.strippingParameterSets(frame).annexB,
                ptsNanos: frame.ptsNanos, keyframe: false)
        }
        await assertViolates(VideoEncoderContract.firstOutputIsAnAnnexBKeyframe, defect)
    }

    /// 输出的是长度前缀格式（编码器的原生输出），没转成 Annex-B。
    func testLengthPrefixedOutputIsCaught() async {
        var defect = Defect()
        defect.rewrite = { frame, _ in
            let avcc = (try? AnnexB.annexBToAvcc(frame.annexB)) ?? Data()
            return VideoFrame(
                codec: frame.codec, annexB: avcc, ptsNanos: frame.ptsNanos, keyframe: frame.keyframe)
        }
        await assertViolates(VideoEncoderContract.firstOutputIsAnAnnexBKeyframe, defect)
    }

    func testWrongCodecLabelIsCaught() async {
        var defect = Defect()
        defect.rewrite = { frame, _ in
            VideoFrame(codec: .h265, annexB: frame.annexB, ptsNanos: frame.ptsNanos, keyframe: frame.keyframe)
        }
        await assertViolates(VideoEncoderContract.firstOutputIsAnAnnexBKeyframe, defect)
    }

    /// 时间戳换成了编码器自己的时钟。
    func testRewrittenTimestampsAreCaught() async {
        var defect = Defect()
        defect.rewrite = { frame, index in
            VideoFrame(
                codec: frame.codec, annexB: frame.annexB, ptsNanos: Int64(index) * 33_333_333,
                keyframe: frame.keyframe)
        }
        await assertViolates(VideoEncoderContract.preservesTimestampsAndOrder, defect)
    }

    /// 把输出里的 SPS 换成另一份（尺寸不变）。
    private static func replacingSPS(
        _ frame: VideoFrame, maxReorderFrames: Int?, colour: SyntheticH264.ColourDescription? = nil
    ) -> VideoFrame {
        guard let units = try? AnnexB.units(in: frame.annexB) else { return frame }
        let swapped = units.map { unit -> Data in
            guard (unit.first ?? 0) & 0x1F == 7, let parsed = try? H264SPS.parse(unit) else { return unit }
            return SyntheticH264.sps(
                displayWidth: parsed.width, displayHeight: parsed.height, maxReorderFrames: maxReorderFrames,
                colour: colour)
        }
        return VideoFrame(
            codec: frame.codec, annexB: NALInspector.annexB(swapped), ptsNanos: frame.ptsNanos,
            keyframe: frame.keyframe)
    }

    /// 苹果编码器的原样输出：没有 B 帧，但参数集里不说。真接收端因此多攒 3 帧。
    func testMissingNoReorderDeclarationIsCaught() async {
        var defect = Defect()
        defect.rewrite = { frame, _ in Self.replacingSPS(frame, maxReorderFrames: nil) }
        await assertViolates(VideoEncoderContract.h264DeclaresNoReordering, defect)
    }

    /// 只给第一个关键帧补了声明（比如只在开流时改写一次），之后的关键帧又是原样。
    func testNoReorderDeclarationOnlyOnTheFirstKeyframeIsCaught() async {
        var defect = Defect()
        defect.rewrite = { frame, index in
            index == 0 ? frame : Self.replacingSPS(frame, maxReorderFrames: nil)
        }
        await assertViolates(VideoEncoderContract.h264DeclaresNoReordering, defect)
    }

    /// 声明是有，可说的是「要攒 2 帧」。
    func testDeclaredReorderDepthAboveZeroIsCaught() async {
        var defect = Defect()
        defect.rewrite = { frame, _ in Self.replacingSPS(frame, maxReorderFrames: 2) }
        await assertViolates(VideoEncoderContract.h264DeclaresNoReordering, defect)
    }

    /// 苹果编码器的原样输出：视频范围的画面，参数集里不写颜色。浏览器按 709 猜，按 601 编的画面偏差 39。
    func testMissingColourDescriptionIsCaught() async {
        var defect = Defect()
        defect.rewrite = { frame, _ in Self.replacingSPS(frame, maxReorderFrames: 0, colour: nil) }
        await assertViolates(VideoEncoderContract.h264DeclaresItsColour, defect)
    }

    /// 不管配置的是哪套矩阵，一律写成 709（写死了一套）。
    func testColourDescriptionIgnoringTheConfiguredMatrixIsCaught() async {
        var defect = Defect()
        defect.rewrite = { frame, _ in
            Self.replacingSPS(frame, maxReorderFrames: 0, colour: .matching(.bt709))
        }
        await assertViolates(VideoEncoderContract.h264DeclaresItsColour, defect)
    }

    /// 写成了全范围：接收端按视频范围解，白被拉到 255、黑被压没。
    func testFullRangeColourDescriptionIsCaught() async {
        var defect = Defect()
        defect.rewrite = { frame, _ in
            Self.replacingSPS(
                frame, maxReorderFrames: 0,
                colour: SyntheticH264.ColourDescription(fullRange: true, matrix: 6))
        }
        await assertViolates(VideoEncoderContract.h264DeclaresItsColour, defect)
    }

    /// 三项颜色里写了「未指明」（2）：写了等于没写。
    func testUnspecifiedPrimariesAreCaught() async {
        var defect = Defect()
        defect.rewrite = { frame, _ in
            Self.replacingSPS(
                frame, maxReorderFrames: 0,
                colour: SyntheticH264.ColourDescription(primaries: 2, transfer: 2, matrix: 6))
        }
        await assertViolates(VideoEncoderContract.h264DeclaresItsColour, defect)
    }

    /// 只有第一个关键帧带颜色说明，之后的关键帧又是原样。
    func testColourDescriptionOnlyOnTheFirstKeyframeIsCaught() async {
        var defect = Defect()
        defect.rewrite = { frame, index in
            index == 0 ? frame : Self.replacingSPS(frame, maxReorderFrames: 0, colour: nil)
        }
        await assertViolates(VideoEncoderContract.h264DeclaresItsColour, defect)
    }

    /// 在输出的最前面垫一个单元。
    private static func prepending(_ unit: Data, to frame: VideoFrame) -> VideoFrame {
        guard let units = try? AnnexB.units(in: frame.annexB) else { return frame }
        return VideoFrame(
            codec: frame.codec, annexB: NALInspector.annexB([unit] + units), ptsNanos: frame.ptsNanos,
            keyframe: frame.keyframe)
    }

    /// 每个访问单元前面带定界符（不少编码器的默认输出）：首帧不是以 SPS 单元打头，接收端会拒收。
    func testAccessUnitDelimiterBeforeTheSPSIsCaught() async {
        var defect = Defect()
        defect.rewrite = { frame, _ in Self.prepending(Data([0x09, 0xF0]), to: frame) }
        await assertViolates(VideoEncoderContract.h264KeyframesStartWithTheSPS, defect)
    }

    /// 关键帧最前面是增强信息（比如编码器把恢复点、时间码放在参数集之前）。
    func testSEIBeforeTheSPSIsCaught() async {
        var defect = Defect()
        defect.rewrite = { frame, _ in
            frame.keyframe ? Self.prepending(Data([0x06, 0x05, 0x01, 0x00, 0x80]), to: frame) : frame
        }
        await assertViolates(VideoEncoderContract.h264KeyframesStartWithTheSPS, defect)
    }

    /// 第一个关键帧是对的，之后的关键帧前面多了定界符：重连、车机回前台后的第一帧正是这种。
    func testOnlyTheFirstKeyframeStartingWithTheSPSIsCaught() async {
        var defect = Defect()
        defect.rewrite = { frame, index in
            index == 0 ? frame : Self.prepending(Data([0x09, 0xF0]), to: frame)
        }
        await assertViolates(VideoEncoderContract.h264KeyframesStartWithTheSPS, defect)
    }

    /// 参数集的次序反了（PPS 在前）。
    func testPPSBeforeTheSPSIsCaught() async {
        var defect = Defect()
        defect.rewrite = { frame, _ in
            guard let units = try? AnnexB.units(in: frame.annexB) else { return frame }
            let isPPS: (Data) -> Bool = { ($0.first ?? 0) & 0x1F == 8 }
            let sorted = units.filter(isPPS) + units.filter { !isPPS($0) }
            return VideoFrame(
                codec: frame.codec, annexB: NALInspector.annexB(sorted), ptsNanos: frame.ptsNanos,
                keyframe: frame.keyframe)
        }
        await assertViolates(VideoEncoderContract.h264KeyframesStartWithTheSPS, defect)
    }

    /// 编码器输出不在允许档次集合内的档次（如 244，High 4:4:4 Predictive）。
    func testProfileTheCarReceiverCannotParseIsCaught() async {
        for profile in [UInt8(244), 44, 83, 86, 88] {
            var defect = Defect()
            defect.rewrite = { frame, _ in
                guard let units = try? AnnexB.units(in: frame.annexB) else { return frame }
                let swapped = units.map { unit -> Data in
                    guard (unit.first ?? 0) & 0x1F == 7, unit.count > 1 else { return unit }
                    var sps = [UInt8](unit)
                    sps[1] = profile
                    return Data(sps)
                }
                return VideoFrame(
                    codec: frame.codec, annexB: NALInspector.annexB(swapped), ptsNanos: frame.ptsNanos,
                    keyframe: frame.keyframe)
            }
            await assertViolates(VideoEncoderContract.h264KeyframesStartWithTheSPS, defect)
        }
    }

    /// 对照：车机认的六种档次都不算违约；片后面带增强信息也不算（只管最前面）。
    func testProfilesTheCarReceiverParsesAreNotViolations() async throws {
        XCTAssertEqual(VideoEncoderContract.h264ProfilesTheCarReceiverParses, [66, 77, 100, 110, 122, 144])
        for profile in VideoEncoderContract.h264ProfilesTheCarReceiverParses.sorted() {
            var defect = Defect()
            defect.rewrite = { frame, _ in
                guard let units = try? AnnexB.units(in: frame.annexB) else { return frame }
                let swapped = units.map { unit -> Data in
                    guard (unit.first ?? 0) & 0x1F == 7, unit.count > 1 else { return unit }
                    var sps = [UInt8](unit)
                    sps[1] = profile
                    return Data(sps)
                }
                return VideoFrame(
                    codec: frame.codec,
                    annexB: NALInspector.annexB(swapped + [Data([0x06, 0x05, 0x01, 0x00, 0x80])]),
                    ptsNanos: frame.ptsNanos, keyframe: frame.keyframe)
            }
            try await VideoEncoderContract.h264KeyframesStartWithTheSPS(setup(defect))
        }
    }

    /// 输出里每个 SPS 的档次（`profile_idc`）。
    private static func profiles(in frame: VideoFrame) -> [UInt8] {
        ((try? AnnexB.units(in: frame.annexB)) ?? []).filter { ($0.first ?? 0) & 0x1F == 7 && $0.count > 1 }
            .map { $0[$0.startIndex + 1] }
    }

    /// 不管配置要哪个档次，一律按自己的默认档出（苹果编码器适配器原来就是写死主档的）。
    func testIgnoringTheConfiguredProfileIsCaught() async {
        var defect = Defect()
        defect.reconfigure = { configuration in
            var fixed = configuration
            fixed.h264Profile = .main
            return fixed
        }
        await assertViolates(VideoEncoderContract.h264ProfileIsTheConfiguredOne, defect)
    }

    /// 第一个关键帧是配置的档次，之后的关键帧换成了别的。
    func testProfileChangingAfterTheFirstKeyframeIsCaught() async {
        var defect = Defect()
        defect.rewrite = { frame, index in
            guard index > 0, let units = try? AnnexB.units(in: frame.annexB) else { return frame }
            let swapped = units.map { unit -> Data in
                guard (unit.first ?? 0) & 0x1F == 7, let parsed = try? H264SPS.parse(unit) else {
                    return unit
                }
                return SyntheticH264.sps(
                    displayWidth: parsed.width, displayHeight: parsed.height, maxReorderFrames: 0,
                    colour: .matching(.bt601), profile: .baseline)
            }
            return VideoFrame(
                codec: frame.codec, annexB: NALInspector.annexB(swapped), ptsNanos: frame.ptsNanos,
                keyframe: frame.keyframe)
        }
        await assertViolates(VideoEncoderContract.h264ProfileIsTheConfiguredOne, defect)
    }

    /// 基线档是退路：开不起来算违约。
    func testRefusingBaselineIsCaught() async {
        var defect = Defect()
        defect.refusedProfiles = [.baseline]
        await assertViolates(VideoEncoderContract.h264ProfileIsTheConfiguredOne, defect)
    }

    /// 换了档次之后别的要求掉了一样（这里：只有基线档的参数集没写颜色）。
    func testDeclarationsMissingUnderOneProfileAreCaught() async {
        var defect = Defect()
        defect.rewrite = { frame, _ in
            Self.profiles(in: frame).contains(66)
                ? Self.replacingSPS(frame, maxReorderFrames: 0, colour: nil) : frame
        }
        await assertViolates(VideoEncoderContract.h264ProfileIsTheConfiguredOne, defect)
    }

    /// 对照：开不了高档、主档的编码器只要明说（抛 `unsupportedConfiguration`）就不算违约。
    func testRefusingOtherProfilesOpenlyIsNotAViolation() async throws {
        var defect = Defect()
        defect.refusedProfiles = [.main, .high]
        try await VideoEncoderContract.h264ProfileIsTheConfiguredOne(setup(defect))
    }

    /// 合成编码器按配置的档次写参数集，三种档次的参数集现成的解析器都读得出尺寸。
    func testSyntheticParameterSetsCarryTheRequestedProfile() throws {
        for profile in H264Profile.allCases {
            let sps = SyntheticH264.sps(
                displayWidth: 1904, displayHeight: 672, maxReorderFrames: 0, colour: .matching(.bt709),
                profile: profile)
            XCTAssertEqual(sps[sps.startIndex + 1], profile.profileIDC)
            let parsed = try H264SPS.parse(sps)
            XCTAssertEqual([parsed.width, parsed.height], [1904, 672], "\(profile)")
            XCTAssertEqual(parsed.profileIDC, profile.profileIDC)
            XCTAssertEqual(try H264ReorderDeclaration.declaredMaxReorderFrames(inSPS: sps), 0, "\(profile)")
            XCTAssertEqual(try H264ColourDescription.declared(inSPS: sps)?.values, .bt709, "\(profile)")
        }
        XCTAssertEqual(H264Profile.allCases.map(\.profileIDC), [66, 77, 100])
        XCTAssertTrue(
            Set(H264Profile.allCases.map(\.profileIDC)).isSubset(
                of: VideoEncoderContract.h264ProfilesTheCarReceiverParses), "可配的档次都得是车机认的")
    }

    /// 只有开头一个关键帧，之后再也不出。
    func testMissingPeriodicKeyframesAreCaught() async {
        var defect = Defect()
        defect.reconfigure = { configuration in
            var endless = configuration
            endless.maxKeyframeInterval = 1_000_000
            return endless
        }
        await assertViolates(VideoEncoderContract.respectsMaxKeyframeInterval, defect)
    }

    /// 每一帧都是关键帧：码率会爆。
    func testAllKeyframesAreCaught() async {
        var defect = Defect()
        defect.force = { _ in true }
        await assertViolates(VideoEncoderContract.forcedKeyframeTakesEffectOnThatFrame, defect)
    }

    func testEncodingAfterFinishIsCaught() async {
        var defect = Defect()
        defect.encodesAfterFinish = true
        await assertViolates(VideoEncoderContract.finishIsFinalAndRepeatable, defect)
    }

    func testAcceptingInvalidConfigurationIsCaught() async {
        var defect = Defect()
        defect.acceptsAnyConfiguration = true
        await assertViolates(VideoEncoderContract.rejectsInvalidConfigurations, defect)
    }

    /// 别的非法配置都拒了，只有「封顶比平均码率还低」悄悄放过（当成不封顶）。
    func testAcceptingACeilingBelowTheAverageIsCaught() async {
        var defect = Defect()
        defect.reconfigure = { configuration in
            var lenient = configuration
            if let ceiling = lenient.bitrateCeilingPercent, ceiling < 100 {
                lenient.bitrateCeilingPercent = nil
            }
            return lenient
        }
        await assertViolates(VideoEncoderContract.rejectsInvalidConfigurations, defect)
    }

    /// 系统编码器的某个模式不认封顶，适配器干脆拒绝这份配置：投屏就起不来了。
    func testRefusingABitrateCeilingIsCaught() async {
        var defect = Defect()
        defect.refusesBitrateCeilings = true
        await assertViolates(VideoEncoderContract.encodesUnderABitrateCeiling, defect)
    }

    /// 封顶之后丢帧丢得厉害（三帧只出一帧）：不报错，画面卡。
    func testStarvingUnderABitrateCeilingIsCaught() async {
        var defect = Defect()
        defect.starvesUnderACeiling = true
        await assertViolates(VideoEncoderContract.encodesUnderABitrateCeiling, defect)
    }

    /// 对照：丢一半（30 帧出 15 帧）还不算违约。
    func testDroppingHalfUnderABitrateCeilingIsNotAViolation() async throws {
        var defect = Defect()
        defect.dropsEveryOtherFrame = true
        try await VideoEncoderContract.encodesUnderABitrateCeiling(setup(defect))
    }

    func testIgnoredForceKeyframeUnderABitrateCeilingIsCaught() async {
        var defect = Defect()
        defect.force = { _ in false }
        await assertViolates(VideoEncoderContract.encodesUnderABitrateCeiling, defect)
    }

    func testFirstOutputNotAKeyframeUnderABitrateCeilingIsCaught() async {
        var defect = Defect()
        defect.rewrite = { frame, index in
            guard index == 0 else { return frame }
            return VideoFrame(
                codec: frame.codec, annexB: frame.annexB, ptsNanos: frame.ptsNanos, keyframe: false)
        }
        await assertViolates(VideoEncoderContract.encodesUnderABitrateCeiling, defect)
    }

    /// 丢掉一帧，却为它的输出等到超时才返回：VideoToolbox 适配器在 60 帧/秒下实际犯过的错，开头卡了 2 秒。
    func testStallingOnDroppedFramesIsCaught() async {
        var defect = Defect()
        defect.dropsEveryOtherFrame = true
        defect.stallBeforeDropMillis = 400
        await assertViolates(VideoEncoderContract.droppedFramesReturnPromptly, defect)
    }

    /// 对照：丢帧本身不违约，只要当场返回。
    func testDroppingPromptlyIsNotAViolation() async throws {
        var defect = Defect()
        defect.dropsEveryOtherFrame = true
        try await VideoEncoderContract.droppedFramesReturnPromptly(setup(defect))
    }

    func testAcceptingForeignPixelsIsCaught() async {
        var defect = Defect()
        defect.acceptsAnyPixels = true
        await assertViolates(VideoEncoderContract.rejectsForeignPixelStorage, defect)
    }
}
