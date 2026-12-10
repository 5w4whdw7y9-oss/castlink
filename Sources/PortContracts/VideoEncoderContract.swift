import CastLinkPorts
import Foundation
import VideoFraming

/// 视频编码端口（`VideoEncoderFactory` + `VideoEncoder`）的契约。每个函数验一条条款，
/// 对任何编码适配器都能跑：画面由调用方给的 `makeFrame` 造（适配器只认自己那种像素句柄）。
///
/// 契约管的是码流的结构与时序。画面内容对不对、码率达不达标、延迟多少，这里验不了。
public enum VideoEncoderContract {
    public struct Setup: Sendable {
        public var factory: any VideoEncoderFactory
        public var codec: VideoCodec
        /// 造一帧被测适配器认识的画面。参数依次是帧序号、时间戳（纳秒）、缓冲区宽、高、旋转量。
        public var makeFrame: @Sendable (Int, Int64, Int, Int, QuarterTurns) -> RawVideoFrame
        /// 一次 `encode` 最多可以用多久（毫秒）。实时编码一帧是几到几十毫秒；这个上限留了一个数量级的余量。
        public var callLimitMillis: Double

        public init(
            factory: any VideoEncoderFactory, codec: VideoCodec = .h264, callLimitMillis: Double = 250,
            makeFrame: @escaping @Sendable (Int, Int64, Int, Int, QuarterTurns) -> RawVideoFrame
        ) {
            self.factory = factory
            self.codec = codec
            self.callLimitMillis = callLimitMillis
            self.makeFrame = makeFrame
        }
    }

    /// 全部条款，带名字；没有测试框架的运行器可以直接遍历。
    public static let clauses: [(name: String, run: @Sendable (Setup) async throws -> Void)] = [
        ("第一帧输出是 Annex-B 关键帧", firstOutputIsAnAnnexBKeyframe),
        ("关键帧在片之前带齐参数集", keyframesCarryParameterSets),
        ("参数集声明的尺寸等于配置尺寸", declaredSizeMatchesConfiguration),
        ("强制关键帧在当帧生效", forcedKeyframeTakesEffectOnThatFrame),
        ("时间戳原样、顺序不变", preservesTimestampsAndOrder),
        ("关键帧间隔不超过上限", respectsMaxKeyframeInterval),
        ("finish 可重复、之后不能再编", finishIsFinalAndRepeatable),
        ("拒绝非法配置", rejectsInvalidConfigurations),
        ("拒绝不认识的像素句柄", rejectsForeignPixelStorage),
        ("调码率后继续可编", keepsEncodingAfterBitrateChange),
        ("丢帧也当场返回", droppedFramesReturnPromptly),
        ("H.264 的参数集声明不重排", h264DeclaresNoReordering),
        ("H.264 的参数集写明颜色", h264DeclaresItsColour),
        ("H.264 的关键帧以 SPS 开头、档次是接收端认的", h264KeyframesStartWithTheSPS),
        ("H.264 的档次等于配置要的档次", h264ProfileIsTheConfiguredOne),
        ("带码率封顶照常出帧", encodesUnderABitrateCeiling),
    ]

    // MARK: 条款

    public static func firstOutputIsAnAnnexBKeyframe(_ setup: Setup) async throws {
        let encoder = try await setup.factory.makeEncoder(configuration(setup))
        let first = try await firstOutput(encoder, setup)
        try require(first.keyframe, "第一帧输出必须是关键帧")
        try require(first.codec == setup.codec, "输出的 codec 应等于配置的 \(setup.codec)，实际 \(first.codec)")
        try require(
            first.annexB.starts(with: [0, 0, 0, 1]) || first.annexB.starts(with: [0, 0, 1]),
            "输出必须以 Annex-B 起始码开头")
        let units = try AnnexB.units(in: first.annexB)
        try require(!units.isEmpty, "输出里没有 NAL 单元")
        await encoder.finish()
    }

    public static func keyframesCarryParameterSets(_ setup: Setup) async throws {
        let encoder = try await setup.factory.makeEncoder(configuration(setup))
        var index = 0
        let first = try await nextOutput(encoder, setup, index: &index, forceKeyframe: false)
        try requireParameterSetsBeforeSlices(first, codec: setup.codec, what: "首个关键帧")
        _ = try await nextOutput(encoder, setup, index: &index, forceKeyframe: false)
        let forced = try await nextOutput(encoder, setup, index: &index, forceKeyframe: true)
        try require(forced.keyframe, "强制关键帧没有生效")
        try requireParameterSetsBeforeSlices(forced, codec: setup.codec, what: "流中途的关键帧")
        await encoder.finish()
    }

    /// 输入的尺寸、方向与输出不同也一样：参数集声明的显示尺寸恒等于配置尺寸。
    /// 只验 H.264（仓库里没有 HEVC 的 SPS 解析器）。
    public static func declaredSizeMatchesConfiguration(_ setup: Setup) async throws {
        guard setup.codec == .h264 else { return }
        let sizes = [(1904, 672), (1280, 720), (854, 480), (1920, 1080)]
        let inputs: [(width: Int, height: Int, rotation: QuarterTurns)] = [
            (1170, 2532, .zero), (1170, 2532, .one), (640, 360, .zero),
        ]
        for (width, height) in sizes {
            for input in inputs {
                let encoder = try await setup.factory.makeEncoder(
                    configuration(setup, width: width, height: height))
                var output: VideoFrame?
                for index in 0..<10 where output == nil {
                    let frame = setup.makeFrame(
                        index, Int64(index) * 33_333_333, input.width, input.height, input.rotation)
                    output = try await encoder.encode(frame, forceKeyframe: false)
                }
                guard let output else { throw ContractViolation("连送 10 帧没有任何输出") }
                let units = try AnnexB.units(in: output.annexB)
                guard let sps = units.first(where: { ($0.first ?? 0) & 0x1F == 7 }) else {
                    throw ContractViolation("关键帧里没有 SPS")
                }
                let parsed = try H264SPS.parse(sps)
                try require(
                    parsed.width == width && parsed.height == height,
                    "配置 \(width)×\(height)、输入 \(input)，SPS 声明的却是 \(parsed.width)×\(parsed.height)")
                await encoder.finish()
            }
        }
    }

    public static func forcedKeyframeTakesEffectOnThatFrame(_ setup: Setup) async throws {
        let encoder = try await setup.factory.makeEncoder(configuration(setup))
        var index = 0
        _ = try await nextOutput(encoder, setup, index: &index, forceKeyframe: false)
        let second = try await nextOutput(encoder, setup, index: &index, forceKeyframe: false)
        let third = try await nextOutput(encoder, setup, index: &index, forceKeyframe: false)
        try require(
            !second.keyframe || !third.keyframe,
            "关键帧间隔上限是 \(configuration(setup).maxKeyframeInterval) 帧，不该每帧都是关键帧")
        let forced = try await nextOutput(encoder, setup, index: &index, forceKeyframe: true)
        try require(forced.keyframe, "forceKeyframe 的那一帧，输出就该是关键帧")
        await encoder.finish()
    }

    public static func preservesTimestampsAndOrder(_ setup: Setup) async throws {
        let encoder = try await setup.factory.makeEncoder(configuration(setup))
        var previous: Int64?
        var outputs = 0
        for index in 0..<30 {
            let pts = 1_000_000_000 + Int64(index) * 33_333_333
            guard let output = try await encoder.encode(frame(setup, index, pts), forceKeyframe: false) else {
                continue
            }
            outputs += 1
            try require(output.ptsNanos == pts, "输出时间戳 \(output.ptsNanos) 应等于输入的 \(pts)")
            if let previous { try require(output.ptsNanos > previous, "输出时间戳应递增") }
            previous = output.ptsNanos
        }
        try require(outputs > 0, "30 帧没有任何输出")
        await encoder.finish()
    }

    public static func respectsMaxKeyframeInterval(_ setup: Setup) async throws {
        let interval = 5
        let encoder = try await setup.factory.makeEncoder(
            configuration(setup, maxKeyframeInterval: interval))
        var sinceKeyframe = 0
        var keyframes = 0
        for index in 0..<26 {
            let pts = Int64(index) * 33_333_333
            guard let output = try await encoder.encode(frame(setup, index, pts), forceKeyframe: false) else {
                continue
            }
            if output.keyframe {
                keyframes += 1
                sinceKeyframe = 0
            } else {
                sinceKeyframe += 1
                try require(
                    sinceKeyframe < interval,
                    "关键帧之后已连出 \(sinceKeyframe) 个增量帧，超过间隔上限 \(interval)")
            }
        }
        try require(keyframes >= 2, "26 帧、间隔上限 \(interval)，至少该有 2 个关键帧，实际 \(keyframes)")
        await encoder.finish()
    }

    public static func finishIsFinalAndRepeatable(_ setup: Setup) async throws {
        let encoder = try await setup.factory.makeEncoder(configuration(setup))
        _ = try await firstOutput(encoder, setup)
        await encoder.finish()
        await encoder.finish()
        do {
            _ = try await encoder.encode(frame(setup, 99, 99 * 33_333_333), forceKeyframe: false)
        } catch VideoEncoderError.finished {
            return
        }
        throw ContractViolation("finish() 之后 encode 应抛 VideoEncoderError.finished")
    }

    public static func rejectsInvalidConfigurations(_ setup: Setup) async throws {
        var invalid: [(String, VideoEncoderConfiguration)] = [
            ("宽为 0", configuration(setup, width: 0)),
            ("高为负", configuration(setup, height: -720)),
            ("宽为奇数", configuration(setup, width: 1281)),
            ("高为奇数", configuration(setup, height: 721)),
            ("帧率为 0", configuration(setup, fps: 0)),
            ("码率为 0", configuration(setup, bitrate: 0)),
            ("关键帧间隔为 0", configuration(setup, maxKeyframeInterval: 0)),
            ("码率封顶低于平均码率", configuration(setup, bitrateCeilingPercent: 99)),
        ]
        let all: [VideoCodec] = [.h264, .h265]
        if let unsupported = all.first(where: { !setup.factory.supportedCodecs.contains($0) }) {
            var configuration = configuration(setup)
            configuration.codec = unsupported
            invalid.append(("不支持的编码 \(unsupported)", configuration))
        }
        for (what, configuration) in invalid {
            do {
                let encoder = try await setup.factory.makeEncoder(configuration)
                await encoder.finish()
            } catch VideoEncoderError.unsupportedConfiguration {
                continue
            }
            throw ContractViolation("\(what)：makeEncoder 应抛 unsupportedConfiguration")
        }
    }

    public static func rejectsForeignPixelStorage(_ setup: Setup) async throws {
        let encoder = try await setup.factory.makeEncoder(configuration(setup))
        let foreign = RawVideoFrame(
            width: 1280, height: 720, ptsNanos: 0, rotation: .zero, pixels: ForeignPixels())
        do {
            _ = try await encoder.encode(foreign, forceKeyframe: false)
        } catch VideoEncoderError.unsupportedPixelStorage {
            await encoder.finish()
            return
        }
        throw ContractViolation("不认识的像素句柄，encode 应抛 unsupportedPixelStorage")
    }

    public static func keepsEncodingAfterBitrateChange(_ setup: Setup) async throws {
        let encoder = try await setup.factory.makeEncoder(configuration(setup))
        var index = 0
        _ = try await nextOutput(encoder, setup, index: &index, forceKeyframe: false)
        await encoder.setBitrate(configuration(setup).bitrate / 2)
        _ = try await nextOutput(encoder, setup, index: &index, forceKeyframe: false)
        await encoder.finish()
    }

    /// 编码器按码控丢帧时得当场交代（返回 `nil`），不能为一帧不会来的输出干等。
    ///
    /// 用 60 帧/秒的配置：实测 VideoToolbox 的低延迟模式在预期帧率高于 30 时，必定丢掉开头的第 1、3、5、7 帧，
    /// 而且「丢了」的通知在提交这一帧的调用返回之前就到了——在那之后才开始等的实现会一直等到超时。
    public static func droppedFramesReturnPromptly(_ setup: Setup) async throws {
        let encoder = try await setup.factory.makeEncoder(
            configuration(setup, fps: 60, bitrate: 5_500_000, maxKeyframeInterval: 120))
        var outputs = 0
        for index in 0..<24 {
            let input = setup.makeFrame(index, Int64(index) * 16_666_667, 1280, 720, .zero)
            let start = DispatchTime.now().uptimeNanoseconds
            let output = try await encoder.encode(input, forceKeyframe: false)
            let millis = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
            try require(
                millis <= setup.callLimitMillis,
                "第 \(index) 帧的 encode 用了 \(Int(millis)) ms（\(output == nil ? "没有输出" : "有输出")），上限 \(Int(setup.callLimitMillis)) ms"
            )
            if output != nil { outputs += 1 }
        }
        try require(outputs > 0, "24 帧没有任何输出")
        await encoder.finish()
    }

    /// 不重排光做到还不够，H.264 的参数集里要写明（VUI 的 `max_num_reorder_frames = 0`）。
    ///
    /// 实测（测试台，真接收端的软件解码器）：看不到这句声明，解码器只能按最保守的情况先攒几帧再出画，
    /// 上屏延迟从约 72 ms 涨到约 173 ms。苹果的编码器不写这一组，要适配器自己补
    /// （`H264ReorderDeclaration`）；补不上不会报错，只会悄悄变慢，所以放进契约里验。
    /// 几种尺寸都验（参数集的写法随尺寸变）；首个关键帧和之后强制出来的关键帧都要带。
    public static func h264DeclaresNoReordering(_ setup: Setup) async throws {
        guard setup.codec == .h264 else { return }
        for (width, height) in [(1904, 672), (1280, 720), (854, 480), (1920, 1080)] {
            let encoder = try await setup.factory.makeEncoder(
                configuration(setup, width: width, height: height))
            var index = 0
            let first = try await nextOutput(encoder, setup, index: &index, forceKeyframe: false)
            try requireNoReordering(first, what: "\(width)×\(height) 的首个关键帧")
            _ = try await nextOutput(encoder, setup, index: &index, forceKeyframe: false)
            let forced = try await nextOutput(encoder, setup, index: &index, forceKeyframe: true)
            try requireNoReordering(forced, what: "\(width)×\(height) 强制出来的关键帧")
            await encoder.finish()
        }
    }

    private static func requireNoReordering(_ frame: VideoFrame, what: String) throws {
        let units = try AnnexB.units(in: frame.annexB)
        let parameterSets = units.filter { ($0.first ?? 0) & 0x1F == 7 }
        try require(!parameterSets.isEmpty, "\(what)里没有 SPS")
        for sps in parameterSets {
            let declared: Int?
            do {
                declared = try H264ReorderDeclaration.declaredMaxReorderFrames(inSPS: sps)
            } catch {
                throw ContractViolation("\(what)的 SPS 解析不了：\(error)")
            }
            guard let declared else {
                throw ContractViolation("\(what)的 SPS 没有声明重排帧数（缺 bitstream_restriction），解码器会先攒帧再出画")
            }
            try require(declared == 0, "\(what)的 SPS 声明要为重排攒 \(declared) 帧，应为 0")
        }
    }

    /// H.264 的参数集里要写明颜色（VUI 的 `video_signal_type`）：视频范围，矩阵与配置的一致。
    ///
    /// 不写的话解码端只能猜。实测真 Chrome（WebCodecs 与 MSE 两条路，三种尺寸）对没写的码流一律按 BT.709 解；
    /// 已测的亿连接收端按 BT.601 解码、忽略该色度标记，所以我们默认按 601 编——这样的码流不写说明，到了浏览器里
    /// 纯绿 `[0,255,0]` 显示成 `[0,216,2]`，偏差 39，写上之后是 2。苹果的编码器拿到视频范围的画面不写这一段，
    /// 要适配器自己补（`H264ColourDescription`）；补不上不会报错，只会悄悄偏色，所以放进契约里验。
    /// 两种矩阵各开一个编码器；首个关键帧和之后强制出来的关键帧都要带。
    ///
    /// 契约管得了的只是「写了什么」。画面是不是真按写的那套算的，由各适配器自己的用例验。
    public static func h264DeclaresItsColour(_ setup: Setup) async throws {
        guard setup.codec == .h264 else { return }
        for (matrix, code) in [(VideoColorMatrix.bt601, UInt8(6)), (.bt709, UInt8(1))] {
            let encoder = try await setup.factory.makeEncoder(configuration(setup, colorMatrix: matrix))
            var index = 0
            let first = try await nextOutput(encoder, setup, index: &index, forceKeyframe: false)
            try requireColour(first, matrix: code, what: "配置 \(matrix) 时的首个关键帧")
            _ = try await nextOutput(encoder, setup, index: &index, forceKeyframe: false)
            let forced = try await nextOutput(encoder, setup, index: &index, forceKeyframe: true)
            try requireColour(forced, matrix: code, what: "配置 \(matrix) 时强制出来的关键帧")
            await encoder.finish()
        }
    }

    private static func requireColour(_ frame: VideoFrame, matrix: UInt8, what: String) throws {
        let units = try AnnexB.units(in: frame.annexB)
        let parameterSets = units.filter { ($0.first ?? 0) & 0x1F == 7 }
        try require(!parameterSets.isEmpty, "\(what)里没有 SPS")
        for sps in parameterSets {
            let declared: H264ColourDescription.Declared?
            do {
                declared = try H264ColourDescription.declared(inSPS: sps)
            } catch {
                throw ContractViolation("\(what)的 SPS 解析不了：\(error)")
            }
            guard let declared else {
                throw ContractViolation("\(what)的 SPS 没有颜色说明（缺 video_signal_type），解码端只能猜按哪套矩阵解")
            }
            try require(!declared.fullRange, "\(what)的 SPS 写的是全范围，应为视频范围")
            guard let values = declared.values else {
                throw ContractViolation("\(what)的 SPS 只写了数值范围，没写原色、传递特性、矩阵")
            }
            try require(
                values.matrix == matrix, "\(what)的 SPS 写的矩阵是 \(values.matrix)，按配置应为 \(matrix)")
            // 2 = 未指明：写了等于没写。
            try require(
                values.primaries != 2 && values.transfer != 2,
                "\(what)的 SPS 把原色或传递特性写成了「未指明」（\(values.primaries) / \(values.transfer)）")
        }
    }

    /// 本契约允许的 H.264 档次（`profile_idc`）：Baseline 66、Main 77、High 100，
    /// 以及 110 / 122 / 144（我们见过的一版车机对其它非通用档次如 244、44、83、86 会解析或解码失败）。
    public static let h264ProfilesTheCarReceiverParses: Set<UInt8> = [66, 77, 100, 110, 122, 144]

    /// H.264 的关键帧：访问单元的第一个单元就是 SPS，档次落在允许的通用档次集合内。
    ///
    /// 我们见过的一版车机要求会话首帧直接以 SPS 单元打头（前置访问单元定界符 9 或增强信息 6 会导致首帧解析失败），
    /// 且解析尺寸与档次须满足协商约束，否则接收端拒收并持续黑屏。这两样出了错都不报在编码器这里，
    /// 只表现为接收端不出画，所以放进契约里验。起始码是几个字节由宿在发送前整理，不归这一条管。
    /// 首个关键帧和之后强制出来的关键帧都要这样：重连、车机回前台之后的第一帧就是强制出来的关键帧。
    public static func h264KeyframesStartWithTheSPS(_ setup: Setup) async throws {
        guard setup.codec == .h264 else { return }
        let encoder = try await setup.factory.makeEncoder(configuration(setup))
        var index = 0
        let first = try await nextOutput(encoder, setup, index: &index, forceKeyframe: false)
        try requireStartsWithSPS(first, what: "首个关键帧")
        _ = try await nextOutput(encoder, setup, index: &index, forceKeyframe: false)
        let forced = try await nextOutput(encoder, setup, index: &index, forceKeyframe: true)
        try requireStartsWithSPS(forced, what: "强制出来的关键帧")
        await encoder.finish()
    }

    /// 配置要哪个档次，产出的就是哪个档次；基线档必须开得起来。
    ///
    /// 档次是给接收端的解码器挑的：对无低延迟模式的硬件解码器而言，基线档天生不重排、最保险；编码器要是不管配置、
    /// 一律按自己的默认档出，「换成保守档试试」这个开关就成了摆设，而且不报错，只能从码流里看出来。
    /// 开不了某个档次的编码器可以在 `makeEncoder` 时抛 `unsupportedConfiguration`，但不能悄悄换成别的；
    /// 基线档是退路，不许抛。每个档次下，前面几条对关键帧的要求（参数集齐全、SPS 开头、声明不重排、写明颜色）
    /// 照样要成立——换了档次，系统编码器给的参数集写法也跟着变。
    public static func h264ProfileIsTheConfiguredOne(_ setup: Setup) async throws {
        guard setup.codec == .h264 else { return }
        for profile in H264Profile.allCases {
            let encoder: any VideoEncoder
            do {
                encoder = try await setup.factory.makeEncoder(configuration(setup, h264Profile: profile))
            } catch VideoEncoderError.unsupportedConfiguration {
                try require(profile != .baseline, "基线档是退路，makeEncoder 不该拒绝")
                continue
            }
            var index = 0
            let first = try await nextOutput(encoder, setup, index: &index, forceKeyframe: false)
            _ = try await nextOutput(encoder, setup, index: &index, forceKeyframe: false)
            let forced = try await nextOutput(encoder, setup, index: &index, forceKeyframe: true)
            for (frame, what) in [(first, "配置 \(profile) 时的首个关键帧"), (forced, "配置 \(profile) 时强制出来的关键帧")] {
                let units = try AnnexB.units(in: frame.annexB)
                let parameterSets = units.filter { ($0.first ?? 0) & 0x1F == 7 }
                try require(!parameterSets.isEmpty, "\(what)里没有 SPS")
                for sps in parameterSets {
                    guard sps.count >= 2 else { throw ContractViolation("\(what)的 SPS 只有 \(sps.count) 个字节") }
                    let produced = sps[sps.startIndex + 1]
                    try require(
                        produced == profile.profileIDC,
                        "\(what)的 SPS 档次是 \(produced)，配置要的是 \(profile.profileIDC)")
                }
                try requireParameterSetsBeforeSlices(frame, codec: .h264, what: what)
                try requireStartsWithSPS(frame, what: what)
                try requireNoReordering(frame, what: what)
                try requireColour(frame, matrix: 6, what: what)
            }
            await encoder.finish()
        }
    }

    /// 带码率封顶的配置得开得起来，而且照常出帧：首帧是关键帧、强制关键帧当帧生效、调过码率之后还能编、
    /// 一秒的画面不能丢掉一半以上。
    ///
    /// 封顶是给接收端有限的缓冲用的（参考实现给系统编码器设的是平均码率的一倍半、按一秒算）。系统编码器的
    /// 某些模式可能不认这一项，或者认了之后丢帧丢得厉害——那样画面会卡，而且不报错，所以放进契约里验。
    /// 封没封住这里验不了（契约的画面没有内容），由各适配器自己的用例去量。
    public static func encodesUnderABitrateCeiling(_ setup: Setup) async throws {
        let encoder: any VideoEncoder
        do {
            encoder = try await setup.factory.makeEncoder(configuration(setup, bitrateCeilingPercent: 150))
        } catch VideoEncoderError.unsupportedConfiguration {
            throw ContractViolation("带码率封顶（150%）的配置，makeEncoder 不该拒绝")
        }
        let forcedIndex = 20
        var outputs = 0
        for index in 0..<30 {
            if index == 10 { await encoder.setBitrate(configuration(setup).bitrate / 2) }
            let input = frame(setup, index, Int64(index) * 33_333_333)
            guard let output = try await encoder.encode(input, forceKeyframe: index == forcedIndex) else {
                continue
            }
            if outputs == 0 { try require(output.keyframe, "带封顶时第一帧输出也必须是关键帧") }
            if index == forcedIndex {
                try require(output.keyframe, "带封顶时 forceKeyframe 的那一帧，输出也该是关键帧")
            }
            outputs += 1
        }
        try require(outputs >= 15, "带封顶时 30 帧只出了 \(outputs) 帧：丢了一半以上")
        await encoder.finish()
    }

    private static func requireStartsWithSPS(_ frame: VideoFrame, what: String) throws {
        let units = try AnnexB.units(in: frame.annexB)
        guard let type = units.first?.first.map({ $0 & 0x1F }) else {
            throw ContractViolation("\(what)里没有 NAL 单元")
        }
        try require(
            type == 7, "\(what)的第一个单元类型是 \(type)，应为 SPS（7）：前面不能垫定界符、增强信息或别的单元")
        for sps in units where (sps.first ?? 0) & 0x1F == 7 {
            guard sps.count >= 2 else { throw ContractViolation("\(what)的 SPS 只有 \(sps.count) 个字节") }
            let profile = sps[sps.startIndex + 1]
            try require(
                h264ProfilesTheCarReceiverParses.contains(profile),
                "\(what)的 SPS 档次是 \(profile)，不在允许的 H.264 档次集合（66 / 77 / 100 / 110 / 122 / 144）内")
        }
    }

    // MARK: 辅助

    /// 契约测试专用的像素句柄：任何适配器都不该认识它。
    private struct ForeignPixels: PixelStorage {}

    private static func configuration(
        _ setup: Setup, width: Int = 1280, height: Int = 720, fps: Int = 30, bitrate: Int = 4_000_000,
        maxKeyframeInterval: Int = 60, colorMatrix: VideoColorMatrix = .bt601,
        h264Profile: H264Profile = .main, bitrateCeilingPercent: Int? = nil
    ) -> VideoEncoderConfiguration {
        VideoEncoderConfiguration(
            codec: setup.codec, width: width, height: height, fps: fps, bitrate: bitrate,
            maxKeyframeInterval: maxKeyframeInterval, colorMatrix: colorMatrix, h264Profile: h264Profile,
            bitrateCeilingPercent: bitrateCeilingPercent)
    }

    private static func frame(_ setup: Setup, _ index: Int, _ ptsNanos: Int64) -> RawVideoFrame {
        setup.makeFrame(index, ptsNanos, 1170, 2532, .zero)
    }

    private static func firstOutput(_ encoder: any VideoEncoder, _ setup: Setup) async throws -> VideoFrame {
        var index = 0
        return try await nextOutput(encoder, setup, index: &index, forceKeyframe: false)
    }

    /// 送帧直到编码器吐出一帧（编码器可以按码控丢帧，但不能一直丢）。
    private static func nextOutput(
        _ encoder: any VideoEncoder, _ setup: Setup, index: inout Int, forceKeyframe: Bool
    ) async throws -> VideoFrame {
        for _ in 0..<10 {
            let current = index
            index += 1
            let input = frame(setup, current, Int64(current) * 33_333_333)
            if let output = try await encoder.encode(input, forceKeyframe: forceKeyframe) { return output }
        }
        throw ContractViolation("连送 10 帧没有任何输出")
    }

    private static func requireParameterSetsBeforeSlices(
        _ frame: VideoFrame, codec: VideoCodec, what: String
    ) throws {
        var seen = Set<Int>()
        for unit in try AnnexB.units(in: frame.annexB) {
            if let rank = NALInspector.parameterSetRank(unit, codec: codec) {
                seen.insert(rank)
            } else if NALInspector.isVCL(unit, codec: codec) {
                break
            }
        }
        let required = NALInspector.requiredRanks(codec: codec)
        try require(
            seen.isSuperset(of: required), "\(what)：片之前的参数集不全（要 \(required.count) 种，有 \(seen.count) 种）")
    }
}
