import CastLinkCore
import CastLinkPorts
import Foundation

/// 画测试画面的人：给尺寸和第几帧，交回一帧没编码的画面。画不出来返回 nil（那一帧就不出）。
///
/// 真的在苹果平台上（往像素缓冲里画彩条和一根走动的竖条，`AppleMedia.TestPicture`）；用例里是替身。
public typealias TestPicturePainter =
    @Sendable (_ width: Int, _ height: Int, _ index: Int, _ ptsNanos: Int64) -> RawVideoFrame?

/// 调试用的内容源：一幅会动的测试画面，按接收端要的尺寸画、经运行环境里的编码器编出来。
///
/// 为什么有它：App 里的内容源只有车载界面，而它要手机的系统先来连才有画面。在那一步通之前，下游整条路——
/// 手机上的真编码器、三种接收端、真车机——在真机上一次都走不到。有了这个源，不等那一步也能看到一幅画面，
/// 知道下游通不通。它不采集屏幕，也不是产品里的内容；只在调试版、带了启动参数时才接进来。
///
/// 节拍按运行环境的钟走（一帧画完编完才挂下一帧的定时器，编得慢就自然降帧，不攒）。接收端要关键帧就在
/// 下一帧给；接收端中途换尺寸，从下一帧起按新尺寸画、换一个编码器编，第一帧就是关键帧。
public final class TestPictureSource: ProjectionSource, @unchecked Sendable {
    public static let sourceID = SourceID("test.picture")
    /// 每秒最多出这么多帧：看通不通用不着更多。
    public static let maxFPS = 30

    public let id = TestPictureSource.sourceID
    public let capabilities = SourceCapabilities(
        codecs: [.h264], maxWidth: 3840, maxHeight: 2160, maxFPS: TestPictureSource.maxFPS,
        providesAudio: false)

    private let painter: TestPicturePainter
    private let lock = NSLock()
    private var running: Running?

    /// 一次 `start` 到 `stop` 之间的东西。
    private struct Running {
        let ticks: AsyncStream<Void>.Continuation
        let task: Task<Void, Never>
        var timer: (any CancelToken)?
        var keyframeWanted = false
        /// 接收端要换成的格式，下一帧起生效。
        var nextFormat: NegotiatedFormat?
    }

    public enum Failure: Error, Equatable {
        case noVideoEncoder
        case alreadyStarted
    }

    public init(painter: @escaping TestPicturePainter) {
        self.painter = painter
    }

    public func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
        guard let factory = env.videoEncoders else { throw Failure.noVideoEncoder }
        guard lock.withLock({ running == nil }) else { throw Failure.alreadyStarted }
        let encoder = try await Self.openEncoder(for: prefer, with: factory, env: env)
        let (ticks, tick) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let (frames, output) = AsyncStream<MediaFrame>.makeStream()
        let painter = self.painter
        let task = Task { [weak self] in
            var encoder = encoder
            var format = prefer
            var index = 0
            var encoded = 0
            var dropped = 0
            let startedAt = env.clock.now()
            for await _ in ticks {
                guard let self else { break }
                let (force, change) = self.lock.withLock { () -> (Bool, NegotiatedFormat?) in
                    defer {
                        self.running?.keyframeWanted = false
                        self.running?.nextFormat = nil
                    }
                    return (self.running?.keyframeWanted ?? false, self.running?.nextFormat)
                }
                if let change, change != format,
                    let replacement = try? await Self.openEncoder(for: change, with: factory, env: env)
                {
                    await encoder.finish()
                    encoder = replacement
                    format = change
                }
                let pts = env.clock.now().nanos - startedAt.nanos
                if let raw = painter(format.width, format.height, index, pts),
                    let frame = try? await encoder.encode(raw, forceKeyframe: force)
                {
                    output.yield(.video(frame))
                    encoded += 1
                } else {
                    dropped += 1
                }
                index += 1
                self.scheduleNextTick(env: env, fps: format.fps)
            }
            await encoder.finish()
            output.finish()
            env.note("testpicture.summary", ["frames": "\(encoded)", "notEncoded": "\(dropped)"])
        }
        let claimed = lock.withLock { () -> Bool in
            guard running == nil else { return false }
            running = Running(ticks: tick, task: task)
            return true
        }
        guard claimed else {
            tick.finish()
            throw Failure.alreadyStarted
        }
        // 第一帧不等：接收端连上来就该有画面。
        tick.yield(())
        return frames
    }

    public func inject(_ event: InputEvent) async {
        guard case .keyframeRequest = event else { return }
        lock.withLock { running?.keyframeWanted = true }
    }

    /// 接收端中途换了要的格式：从下一帧起按新的画、新开一个编码器编。只换尺寸和帧率，编码格式不换。
    public func reformat(to format: NegotiatedFormat) async -> Bool {
        guard format.videoCodec == .h264 else { return false }
        return lock.withLock { () -> Bool in
            guard running != nil else { return false }
            running?.nextFormat = format
            return true
        }
    }

    public func stop() async {
        let stopped = lock.withLock { () -> Running? in
            defer { running = nil }
            return running
        }
        guard let stopped else { return }
        stopped.timer?.cancel()
        stopped.ticks.finish()
        await stopped.task.value
    }

    private func scheduleNextTick(env: RuntimeEnv, fps: Int) {
        let interval = TimeSpan(nanos: 1_000_000_000 / Int64(Self.paced(fps)))
        guard let ticks = lock.withLock({ running?.ticks }) else { return }
        // 定时器在锁外面挂：挂的那一下不握着锁去叫别人。挂完发现已经停了，就撤掉它。
        let timer = env.clock.schedule(after: interval) { ticks.yield(()) }
        let stopped = lock.withLock { () -> Bool in
            guard running != nil else { return true }
            running?.timer = timer
            return false
        }
        if stopped { timer.cancel() }
    }

    private static func paced(_ fps: Int) -> Int { min(max(fps, 1), maxFPS) }

    /// 码率照每像素每帧 0.1 比特给（彩条好压，这个数只是别让码控把它压花）：1904×672、每秒 30 帧约 3.8 Mbps。
    private static func openEncoder(
        for format: NegotiatedFormat, with factory: any VideoEncoderFactory, env: RuntimeEnv
    ) async throws -> any VideoEncoder {
        let fps = paced(format.fps)
        let configuration = VideoEncoderConfiguration(
            codec: format.videoCodec, width: format.width, height: format.height, fps: fps,
            bitrate: max(500_000, format.width * format.height * fps / 10),
            maxKeyframeInterval: fps * 2, h264Profile: .baseline)
        let encoder = try await factory.makeEncoder(configuration)
        env.note(
            "encoder.open",
            [
                "codec": "\(configuration.codec)", "size": "\(configuration.width)x\(configuration.height)",
                "fps": "\(configuration.fps)", "bitrate": "\(configuration.bitrate)",
            ])
        return encoder
    }
}
