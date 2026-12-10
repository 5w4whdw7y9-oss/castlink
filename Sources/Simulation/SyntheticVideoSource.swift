import CastLinkCore
import CastLinkPorts
import Foundation

/// 合成视频源：产出确定性的「伪 H.264」访问单元，无需真屏幕/真编码器。
/// 每帧字节由帧号派生，便于端到端断言帧的完整性与顺序。
/// 本源不产出真编码器的合法 SPS/PPS 比特流，仅用于驱动测试管道搬运帧。
public final class SyntheticVideoSource: ProjectionSource, @unchecked Sendable {
    public let id = SourceID("synthetic.video")
    public let capabilities: SourceCapabilities
    private let frameCount: Int
    private let keyframeEvery: Int

    public init(
        frameCount: Int = 30, keyframeEvery: Int = 15,
        capabilities: SourceCapabilities = SourceCapabilities(
            codecs: [.h264], maxWidth: 1920, maxHeight: 1080, maxFPS: 60, providesAudio: false)
    ) {
        self.frameCount = frameCount
        self.keyframeEvery = keyframeEvery
        self.capabilities = capabilities
    }

    /// 给定帧号，产出确定性的 Annex-B 字节：起始码 + 一个单元（单元头 + 16 个字符的十六进制帧号 + 填充）。
    ///
    /// 这是占位的数据，不是能解的画面：单元类型取「未指定」的 31，整帧除了起始码没有 0 字节——里面不会
    /// 凑出第二个起始码，也不会碰巧长得像参数集或者画面单元（接收端按单元类型办事的地方不会被它带偏）。
    public static func syntheticAnnexB(frameIndex: Int) -> Data {
        var d = Data([0x00, 0x00, 0x00, 0x01, 0x7F])
        d.append(contentsOf: String(format: "%016llx", UInt64(truncatingIfNeeded: frameIndex)).utf8)
        // 可校验填充：每字节 = 0x80 + (帧号 + 位置) mod 128
        for i in 0..<16 { d.append(0x80 | UInt8(truncatingIfNeeded: (frameIndex + i) & 0x7F)) }
        return d
    }

    public func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<
        MediaFrame
    > {
        let count = frameCount
        let kf = keyframeEvery
        let fps = max(1, prefer.fps)
        let codec = prefer.videoCodec
        return AsyncStream { continuation in
            for i in 0..<count {
                let pts = Int64(i) &* (1_000_000_000 / Int64(fps))
                let frame = VideoFrame(
                    codec: codec,
                    annexB: Self.syntheticAnnexB(frameIndex: i),
                    ptsNanos: pts,
                    keyframe: i % kf == 0
                )
                continuation.yield(.video(frame))
            }
            continuation.finish()
        }
    }

    public func inject(_ event: InputEvent) async {}
    public func stop() async {}
}
