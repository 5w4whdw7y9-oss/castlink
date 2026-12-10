import BrowserReceiver
import CastLinkCore
import CastLinkPorts
import Foundation
import PosixNetworking
import SystemRuntime

/// `castlink-preview bench`：量浏览器接收端**服务端每帧的开销**（不含网络、不含浏览器解码）。
///
/// 走的是与产品相同的管道：`BrowserReceiverSink` → 多观众会话 → 每观众会话 → 发送队列，
/// 只是把观众换成进程内的计数通道。帧是按 1080p 码流的典型大小合成的（关键帧约 200 KB、每 60 帧
/// 一个；差分帧约 20 KB），只有 NAL 头是真的——服务端这一段只看 NAL 类型，不解码。
///
/// 要用发布构建来量：`swift build -c release --product castlink-preview`。
enum BenchCommand {
    static func run(_ raw: [String]) async throws {
        let arguments = try Arguments(
            raw, valueOptions: ["frames", "key-bytes", "delta-bytes"], flagOptions: [])
        let frames = try arguments.int("frames", default: 3000, in: 60...1_000_000)
        let keyBytes = try arguments.int("key-bytes", default: 200_000, in: 16...8_000_000)
        let deltaBytes = try arguments.int("delta-bytes", default: 20_000, in: 16...8_000_000)
        let stream = (0..<frames).map { index -> VideoFrame in
            let key = index % 60 == 0
            return syntheticFrame(key: key, bytes: key ? keyBytes : deltaBytes, index: index)
        }
        let megabytes = Double(stream.reduce(0) { $0 + $1.annexB.count }) / 1_048_576
        print("码流：\(frames) 帧，关键帧 \(keyBytes) 字节（每 60 帧一个），差分帧 \(deltaBytes) 字节，共 \(fixed(megabytes, 1)) MiB")
        print("每帧开销 = 进程 CPU 时间 / 帧数（含全部观众）；吞吐按墙钟算。\n")

        // 单步：规范化（NAL 扫描 + 参数集缓存），与观众数无关，每帧做一次。
        var normalizer = BrowserVideoNormalizer()
        let normalize = measure { for frame in stream { _ = normalizer.normalize(frame) } }
        report("规范化（每帧一次）", frames: frames, megabytes: megabytes, normalize)

        // 单步：H.264 → fMP4 片段（MSE 路径每个观众各做一次）。
        var packager = Fmp4StreamPackager(fallbackWidth: 1920, fallbackHeight: 1080, frameDuration: 1500)
        let package = measure {
            for frame in stream { _ = packager.push(annexB: frame.annexB, keyframe: frame.keyframe) }
        }
        report("fMP4 打包（MSE 每观众一次）", frames: frames, megabytes: megabytes, package)

        // 整条管道：Sink → 各观众会话 → 发送队列 → 计数通道。
        for (decoder, viewers) in [("webcodecs", 1), ("webcodecs", 4), ("mse", 1), ("mse", 4)] {
            let result = try await pipeline(stream: stream, decoder: decoder, viewers: viewers)
            report("整条管道 \(decoder) × \(viewers) 位观众", frames: frames, megabytes: megabytes, result)
        }
    }

    // MARK: - 管道

    private static func pipeline(stream: [VideoFrame], decoder: String, viewers: Int) async throws -> Timing {
        let listener = BenchListener()
        let sink = BrowserReceiverSink(makeListener: { _ in listener })
        let env = RuntimeEnv(clock: SystemClock(), random: SystemRandom(), fabric: PosixTransportFabric())
        var peers: [DiscoveredPeer] = []
        for await peer in sink.discover(env: env) { peers.append(peer) }
        guard let peer = peers.first else { throw ToolError("浏览器 Sink 没有产出接入点") }
        let session = try await sink.connect(to: peer, env: env)

        // 每位观众就绪时会向内容源要一个关键帧：数够了就说明都就绪了。
        let channels = (0..<viewers).map { _ in CountingChannel() }
        var requests = session.inputEvents.makeAsyncIterator()
        for channel in channels {
            listener.connect(channel)
            channel.push(#"{"type":"ready","decoder":"\#(decoder)","viewer":"bench","h265":false}"#)
        }
        var ready = 0
        while ready < viewers, let event = await requests.next() {
            if event == .keyframeRequest { ready += 1 }
        }

        var sent = 0
        var timing = Timing()
        let cpuStart = processCPUSeconds()
        let wallStart = ProcessInfo.processInfo.systemUptime
        for frame in stream {
            try await session.send(.video(frame))
            sent += 1
            // 计数通道收得再快，发送任务也可能一时没轮到；别让积压攒到触发拥塞丢帧（那样量的就不是同一件事了）。
            while channels.contains(where: { sent - $0.videoMessages > 30 }) { await Task.yield() }
        }
        while channels.contains(where: { $0.videoMessages < sent }) { await Task.yield() }
        timing.wall = ProcessInfo.processInfo.systemUptime - wallStart
        timing.cpu = processCPUSeconds() - cpuStart
        timing.bytesOut = channels.reduce(0) { $0 + $1.bytes }
        await session.teardown()
        return timing
    }

    // MARK: - 计量

    private struct Timing {
        var wall: Double = 0
        var cpu: Double = 0
        var bytesOut = 0
    }

    private static func measure(_ work: () -> Void) -> Timing {
        var timing = Timing()
        let cpuStart = processCPUSeconds()
        let wallStart = ProcessInfo.processInfo.systemUptime
        work()
        timing.wall = ProcessInfo.processInfo.systemUptime - wallStart
        timing.cpu = processCPUSeconds() - cpuStart
        return timing
    }

    private static func processCPUSeconds() -> Double {
        var time = timespec()
        clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &time)
        return Double(time.tv_sec) + Double(time.tv_nsec) / 1_000_000_000
    }

    private static func fixed(_ value: Double, _ digits: Int) -> String {
        String(format: "%.\(digits)f", value)
    }

    private static func report(_ name: String, frames: Int, megabytes: Double, _ timing: Timing) {
        let microsPerFrame = timing.cpu * 1_000_000 / Double(frames)
        let fps = Double(frames) / max(timing.wall, 1e-9)
        var line = "\(name)：CPU \(fixed(microsPerFrame, 1)) 微秒/帧，吞吐 \(fixed(fps, 0)) 帧/秒"
        line += "（\(fixed(megabytes / max(timing.wall, 1e-9), 0)) MiB/秒）"
        if timing.bytesOut > 0 { line += "，送出 \(fixed(Double(timing.bytesOut) / 1_048_576, 1)) MiB" }
        print(line)
    }

    /// 合成一帧：NAL 头是真的（关键帧 = SPS + PPS + IDR，差分帧 = 非 IDR 片），负载是填充字节。
    private static func syntheticFrame(key: Bool, bytes: Int, index: Int) -> VideoFrame {
        let startCode = Data([0, 0, 0, 1])
        var annexB = Data(capacity: bytes + 32)
        if key {
            annexB.append(startCode)
            annexB.append(contentsOf: [0x67, 0x42, 0x00, 0x1F, 0xAB])
            annexB.append(startCode)
            annexB.append(contentsOf: [0x68, 0xCE, 0x3C, 0x80])
        }
        annexB.append(startCode)
        annexB.append(key ? 0x65 : 0x41)
        annexB.append(Data(repeating: 0xAA, count: bytes))
        return VideoFrame(codec: .h264, annexB: annexB, ptsNanos: Int64(index) * 16_666_667, keyframe: key)
    }
}

/// 进程内的观众接入口。
private final class BenchListener: BrowserChannelListener, @unchecked Sendable {
    let viewers: AsyncStream<any BrowserChannel>
    private let continuation: AsyncStream<any BrowserChannel>.Continuation

    init() {
        var continuation: AsyncStream<any BrowserChannel>.Continuation!
        self.viewers = AsyncStream { continuation = $0 }
        self.continuation = continuation
    }

    func connect(_ channel: any BrowserChannel) { continuation.yield(channel) }
    func close() async { continuation.finish() }
}

/// 只计数、不落地的观众通道。
private final class CountingChannel: BrowserChannel, @unchecked Sendable {
    let incoming: AsyncStream<BrowserMessage>
    private let continuation: AsyncStream<BrowserMessage>.Continuation
    private let lock = NSLock()
    private var byteCount = 0
    private var binaryCount = 0
    private var videoCount = 0

    init() {
        var continuation: AsyncStream<BrowserMessage>.Continuation!
        self.incoming = AsyncStream { continuation = $0 }
        self.continuation = continuation
    }

    var bytes: Int { lock.withLock { byteCount } }
    var binaryMessages: Int { lock.withLock { binaryCount } }
    /// 收到的画面消息数（WebCodecs 的帧，或 fMP4 的片段；不含 init 段）。
    var videoMessages: Int { lock.withLock { videoCount } }

    func push(_ json: String) { continuation.yield(.text(Data(json.utf8))) }

    func send(_ message: BrowserMessage) async throws {
        lock.withLock {
            byteCount += message.byteCount
            guard case .binary(let data) = message, let opcode = data.first else { return }
            binaryCount += 1
            if opcode != BrowserWire.opFmp4Init && opcode != BrowserWire.opAudio { videoCount += 1 }
        }
    }

    func close() async { continuation.finish() }
}
