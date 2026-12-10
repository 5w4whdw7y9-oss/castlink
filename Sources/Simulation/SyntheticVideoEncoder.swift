import CastLinkPorts
import Foundation

/// 合成画面的「像素」：只有一个帧序号。合成编码器把它写进码流，端到端用例据此认帧。
public struct SyntheticPixels: PixelStorage, Equatable {
    public let frameIndex: Int
    public init(frameIndex: Int) { self.frameIndex = frameIndex }
}

/// 合成编码器写进每一帧片载荷里的标记：哪一帧画面、什么时间戳。
public struct SyntheticFrameTag: Sendable, Equatable {
    public let frameIndex: Int
    public let ptsNanos: Int64
    public init(frameIndex: Int, ptsNanos: Int64) {
        self.frameIndex = frameIndex
        self.ptsNanos = ptsNanos
    }
}

/// 脚本化的合成采集：测试调 `emit` 送一帧「屏幕画面」，调 `finish` 结束采集。
public final class SyntheticScreenCapture: VideoCapture, @unchecked Sendable {
    public let frames: AsyncStream<RawVideoFrame>
    private let continuation: AsyncStream<RawVideoFrame>.Continuation
    private let lock = NSLock()
    private var nextIndex = 0
    private let width: Int
    private let height: Int

    /// - Parameters:
    ///   - width / height: 缓冲区尺寸，默认是一块竖屏手机屏。
    ///   - keepsOnlyLatest: 真实采集在消费跟不上时只留最新一帧。测试默认关掉，让脚本里的每一帧都送达；
    ///     要测「采集比编码快」时打开。
    public init(width: Int = 1170, height: Int = 2532, keepsOnlyLatest: Bool = false) {
        self.width = width
        self.height = height
        var made: AsyncStream<RawVideoFrame>.Continuation!
        self.frames = AsyncStream(bufferingPolicy: keepsOnlyLatest ? .bufferingNewest(1) : .unbounded) {
            made = $0
        }
        self.continuation = made
    }

    /// 送出一帧，返回它的帧序号（从 0 递增）。
    @discardableResult
    public func emit(ptsNanos: Int64, rotation: QuarterTurns = .zero) -> Int {
        let index = lock.withLock {
            defer { nextIndex += 1 }
            return nextIndex
        }
        continuation.yield(
            RawVideoFrame(
                width: width, height: height, ptsNanos: ptsNanos, rotation: rotation,
                pixels: SyntheticPixels(frameIndex: index)))
        return index
    }

    public func finish() { continuation.finish() }
}

/// 合成编码器工厂：编码器端口的仿真实现，不需要真编码器、真像素。
public final class SyntheticVideoEncoderFactory: VideoEncoderFactory, @unchecked Sendable {
    public let supportedCodecs: [VideoCodec]
    private let lock = NSLock()
    private var made: [SyntheticVideoEncoder] = []
    private var makeFailures: [VideoEncoderError] = []

    public init(supportedCodecs: [VideoCodec] = [.h264, .h265]) {
        self.supportedCodecs = supportedCodecs
    }

    /// 至今开过的编码器，按先后。
    public var encoders: [SyntheticVideoEncoder] { lock.withLock { made } }

    /// 让接下来的一次 `makeEncoder` 抛这个错。可多次调用排队。
    public func failNextMake(with error: VideoEncoderError) {
        lock.withLock { makeFailures.append(error) }
    }

    public func makeEncoder(_ configuration: VideoEncoderConfiguration) async throws -> any VideoEncoder {
        let scripted: VideoEncoderError? = lock.withLock {
            makeFailures.isEmpty ? nil : makeFailures.removeFirst()
        }
        if let scripted { throw scripted }
        try configuration.validate(supportedCodecs: supportedCodecs)
        let encoder = SyntheticVideoEncoder(configuration: configuration)
        lock.withLock { made.append(encoder) }
        return encoder
    }
}

/// 合成编码器：产出结构合法的码流，内容是标记而不是画面。
///
/// - H.264：关键帧 = SPS + PPS + IDR 片，SPS 是 `SyntheticH264` 编出的真 SPS，声明的尺寸等于配置尺寸，
///   并声明不重排、写明颜色（视频范围 + 配置的矩阵）；增量帧 = 一个 P 片。
/// - H.265：只保证 NAL 类型结构（VPS / SPS / PPS / IDR / 普通片），**参数集内容是占位**，解不出尺寸。
/// - 每帧的片载荷里写着 `SyntheticFrameTag`，用 `tag(of:)` 读回。
/// - 像素句柄必须是 `SyntheticPixels`；缩放与旋转只体现在「输出尺寸恒为配置尺寸」上。
public final class SyntheticVideoEncoder: VideoEncoder, @unchecked Sendable {
    /// 脚本化的单帧故障。
    public enum Fault: Sendable, Equatable {
        /// 按码控丢掉这一帧（`encode` 返回 nil）。
        case drop
        /// 这一帧编码失败。
        case fail(String)
    }

    public let configuration: VideoEncoderConfiguration
    private let lock = NSLock()
    private var faults: [Fault] = []
    private var invalidated = false
    private var finished = false
    private var framesSinceKeyframe: Int?
    private var bitrateLog: [Int] = []
    private var forcedLog: [Int] = []
    private var encodeCalls = 0

    init(configuration: VideoEncoderConfiguration) {
        self.configuration = configuration
    }

    /// 让接下来的一次 `encode` 出这个故障。可多次调用排队。
    public func injectFault(_ fault: Fault) {
        lock.withLock { faults.append(fault) }
    }

    /// 模拟会话被系统收走：此后每次 `encode` 都抛 `sessionInvalidated`。
    public func invalidate() {
        lock.withLock { invalidated = true }
    }

    /// `setBitrate` 被调用过的值，按先后。
    public var bitrates: [Int] { lock.withLock { bitrateLog } }
    /// 带 `forceKeyframe: true` 的调用所对应的帧序号，按先后。
    public var forcedKeyframes: [Int] { lock.withLock { forcedLog } }
    /// `encode` 被调用的次数。
    public var encodeCallCount: Int { lock.withLock { encodeCalls } }
    public var isFinished: Bool { lock.withLock { finished } }

    private enum Step {
        case frame(keyframe: Bool, index: Int)
        case dropped
        case failure(VideoEncoderError)
    }

    public func encode(_ frame: RawVideoFrame, forceKeyframe: Bool) async throws -> VideoFrame? {
        let step: Step = lock.withLock {
            encodeCalls += 1
            if finished { return .failure(.finished) }
            if invalidated { return .failure(.sessionInvalidated) }
            guard let pixels = frame.pixels as? SyntheticPixels else {
                return .failure(.unsupportedPixelStorage)
            }
            if forceKeyframe { forcedLog.append(pixels.frameIndex) }
            if !faults.isEmpty {
                switch faults.removeFirst() {
                case .drop: return .dropped
                case .fail(let reason): return .failure(.failed(reason))
                }
            }
            let due = framesSinceKeyframe.map { $0 + 1 >= configuration.maxKeyframeInterval } ?? true
            let keyframe = forceKeyframe || due
            framesSinceKeyframe = keyframe ? 0 : (framesSinceKeyframe ?? 0) + 1
            return .frame(keyframe: keyframe, index: pixels.frameIndex)
        }
        switch step {
        case .failure(let error):
            throw error
        case .dropped:
            return nil
        case .frame(let keyframe, let index):
            let tag = SyntheticFrameTag(frameIndex: index, ptsNanos: frame.ptsNanos)
            return VideoFrame(
                codec: configuration.codec,
                annexB: Self.accessUnit(configuration, tag: tag, keyframe: keyframe),
                ptsNanos: frame.ptsNanos, keyframe: keyframe)
        }
    }

    public func setBitrate(_ bitsPerSecond: Int) async {
        lock.withLock { bitrateLog.append(bitsPerSecond) }
    }

    public func finish() async {
        lock.withLock { finished = true }
    }

    // MARK: 码流

    private static let tagMarker = UInt8(ascii: "#")

    /// 读回合成编码器写进某一帧的标记；不是合成编码器产出的帧返回 nil。
    public static func tag(of frame: VideoFrame) -> SyntheticFrameTag? {
        guard let marker = frame.annexB.lastIndex(of: tagMarker),
            let text = String(data: frame.annexB[frame.annexB.index(after: marker)...], encoding: .ascii)
        else { return nil }
        let parts = text.split(separator: "@")
        guard parts.count == 2, let index = Int(parts[0]), let pts = Int64(parts[1]) else { return nil }
        return SyntheticFrameTag(frameIndex: index, ptsNanos: pts)
    }

    /// 标记写成 ASCII（`#帧序号@时间戳`），不含零字节，不会在载荷里伪造出起始码。
    private static func tagBytes(_ tag: SyntheticFrameTag) -> Data {
        Data("#\(tag.frameIndex)@\(tag.ptsNanos)".utf8)
    }

    private static func accessUnit(
        _ configuration: VideoEncoderConfiguration, tag: SyntheticFrameTag, keyframe: Bool
    ) -> Data {
        let startCode = SyntheticH264.startCode
        switch configuration.codec {
        case .h264:
            // 片头首字节的最高位是 first_mb_in_slice == 0；0x88 起头是 I 片，0x9A 起头是 P 片。
            if keyframe {
                return SyntheticH264.keyframe(
                    displayWidth: configuration.width, displayHeight: configuration.height,
                    payload: Data([0x88]) + tagBytes(tag), maxReorderFrames: 0,
                    colour: .matching(configuration.colorMatrix), profile: configuration.h264Profile)
            }
            return startCode + Data([0x41, 0x9A]) + tagBytes(tag)
        case .h265:
            // NAL 头两字节：类型在首字节的 1–6 位；第二字节 0x01 = 层 0、时域层 0。
            // 片的首字节最高位是 first_slice_segment_in_pic_flag。
            let slice = Data([keyframe ? 0x26 : 0x02, 0x01, 0x80]) + tagBytes(tag)
            guard keyframe else { return startCode + slice }
            let parameterSets: [Data] = [
                Data([0x40, 0x01, 0x0C, 0x01]),  // VPS（占位内容）
                Data([0x42, 0x01, 0x01, 0x01]),  // SPS（占位内容）
                Data([0x44, 0x01, 0xC1, 0x72]),  // PPS（占位内容）
            ]
            return parameterSets.reduce(Data()) { $0 + startCode + $1 } + startCode + slice
        }
    }
}
