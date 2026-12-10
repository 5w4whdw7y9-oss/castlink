import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation

/// 演示 / 预览用的内容源：合成画面（`SyntheticScreenCapture`）+ 合成编码器（真 SPS）。
///
/// 演示世界用它把「正在投屏」这件事演出来，在界面上顶的是产品里那一种内容源（车载界面）的位置，所以用它的标识；
/// 画面是合成的，和真的车载界面无关。`DemoWorld.changeScreen()` 往里送一帧，编码成按协商尺寸的真关键帧 /
/// 增量帧，交给虚拟亿连车机（它的首帧尺寸校验要真 SPS）。不做节流、静止补帧、重连那些产品逻辑。
public final class DemoContentSource: ProjectionSource, @unchecked Sendable {
    /// 和产品里车载界面那个源同一个标识（`CarPlaySameDeviceSource`），界面上显示成「车载界面」。
    public static let sourceID = SourceID("carplay.same-device")
    public let id = DemoContentSource.sourceID
    public let capabilities = SourceCapabilities(
        codecs: [.h264], maxWidth: 1920, maxHeight: 1080, maxFPS: 60, providesAudio: false)

    private let capture: SyntheticScreenCapture
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var keyframeWanted = false
    private var received: [TouchEvent] = []

    /// 送进来的触摸留最近多少下。
    static let touchesKept = 256

    /// 这一个内容源一开始就起不来、说的是这一种原因（`DemoWorld.refuseCasts(because:)`）；平常是 nil。
    private let refusal: ContentSourceEnding?

    public init(capture: SyntheticScreenCapture, refusal: ContentSourceEnding? = nil) {
        self.capture = capture
        self.refusal = refusal
    }

    /// 送进来的触摸，按先后（最多最近 `touchesKept` 下）。画面是合成的、对触摸没反应；留着是让用例和预览看得出
    /// 「到了内容源」。
    public var touches: [TouchEvent] { lock.withLock { received } }

    public func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
        if let refusal { throw DemoContentRefusal(endingBeforeFirstPicture: refusal) }
        guard let factory = env.videoEncoders else { throw DemoContentError.noEncoder }
        let configuration = VideoEncoderConfiguration(
            codec: prefer.videoCodec, width: prefer.width, height: prefer.height, fps: max(1, prefer.fps),
            bitrate: 4_000_000, maxKeyframeInterval: max(1, prefer.fps * 2))
        let encoder = try await factory.makeEncoder(configuration)
        env.note(
            "encoder.open",
            [
                "codec": "\(configuration.codec)",
                "size": "\(configuration.width)x\(configuration.height)",
                "fps": "\(configuration.fps)", "bitrate": "\(configuration.bitrate)",
            ])
        let frames = capture.frames
        let (stream, continuation) = AsyncStream<MediaFrame>.makeStream()
        let started = Task { [weak self] in
            for await raw in frames {
                guard let self else { break }
                let force = self.lock.withLock { () -> Bool in
                    defer { self.keyframeWanted = false }
                    return self.keyframeWanted
                }
                if let encoded = try? await encoder.encode(raw, forceKeyframe: force) {
                    continuation.yield(.video(encoded))
                }
            }
            await encoder.finish()
            continuation.finish()
        }
        lock.withLock { task = started }
        return stream
    }

    public func inject(_ event: InputEvent) async {
        switch event {
        case .keyframeRequest:
            lock.withLock { keyframeWanted = true }
        case .touch(let touch):
            lock.withLock {
                received.append(touch)
                if received.count > Self.touchesKept {
                    received.removeFirst(received.count - Self.touchesKept)
                }
            }
        default:
            break
        }
    }

    public func stop() async {
        let running = lock.withLock { () -> Task<Void, Never>? in
            defer { task = nil }
            return task
        }
        running?.cancel()
        capture.finish()
    }
}

public enum DemoContentError: Error, Sendable { case noEncoder }

/// 演示的内容源照吩咐起不来（`DemoWorld.refuseCasts(because:)`）：带着是哪一种原因，和产品里的内容源一个报法。
public struct DemoContentRefusal: ContentSourceFailure, Sendable {
    public let endingBeforeFirstPicture: ContentSourceEnding?
}
