import CastLinkCore
import CastLinkPorts
import EasyConnProtocol
import EasyConnSink
import Foundation
import Simulation
import SystemRuntime
import VideoFraming

/// `castlink-preview bench-easyconn`：量亿连宿**发送路径上画面每一帧的开销**——从会话的 `send` 收到一帧
/// （Annex-B）起，到这一帧的字节交到视频口的连接上、对面取走为止。
///
/// 对面是一台只会握手和拉帧的车机（内存网络，不解码、不留帧）：它收到一帧就再要一帧，手机这头一帧一帧地
/// 给——上一帧被取走了才交下一帧，所以量到的是「管道空着时过一帧」的开销，不是攒着一起发的。车机那一头
/// 读字节、发拉帧请求的那点时间也在进程的处理器时间里，算作这条路的一部分。
///
/// 分两段：
/// 1. 只有整理：把一帧整理成线上的样子（`EasyConnMirrorVideo.prepare`：去掉分隔符和补充信息、起始码
///    统一成四字节、关键帧的参数集挪到最前面）。会话的 `send` 里每一帧都要过它。
/// 2. 会话整段：`send` → 整理 → 核对尺寸 → 排队 → 按车机的拉帧请求加上长度前缀发出去。
///
/// 报法和 `bench-carplay` 一样：每帧占多少处理器时间、每秒能过多少帧；垫了 `Tools/bench/malloc-count.so`
/// 的话再报每帧分配几次、要了多少字节。要用发布构建来量，整套跑法在 `Tools/bench/easyconn-send.sh`。
enum EasyConnBenchCommand {
    static func run(_ raw: [String]) async throws {
        let arguments = try Arguments(raw, valueOptions: ["h264", "repeat", "stage"], flagOptions: [])
        guard let path = arguments.string("h264") else {
            throw ToolError("要给 --h264 <Annex-B 码流文件>（用 Tools/bench/easyconn-send.sh 会现编一段）")
        }
        let repeats = try arguments.int("repeat", default: 1, in: 1...1000)
        let only = arguments.string("stage")

        let clip = try Clip(contentsOf: path, repeats: repeats)
        print(
            "码流：\(clip.frames.count) 帧（其中关键帧 \(clip.keyframes) 个），编码尺寸 \(clip.width)×\(clip.height)，"
                + "画面一共 \(benchFixed(clip.megabytes, 1)) MiB，平均每帧 \(clip.averageBytes) 字节，"
                + "最大 \(clip.largestBytes) 字节")
        print(
            "每帧开销 = 进程的处理器时间 / 帧数；吞吐按墙钟算。"
                + (BenchAllocations.isCounting ? "" : "（没有垫分配计数，不报分配次数）") + "\n")

        if only == nil || only == "frame" { frame(clip) }
        if only == nil || only == "session" { try await session(clip) }
    }

    // MARK: - 第 1 段：只有整理

    private static func frame(_ clip: Clip) {
        var bytes = 0
        var remembered: EasyConnMirrorVideo.ParameterSets?
        let result = BenchTiming.measure {
            for frame in clip.frames {
                let prepared = EasyConnMirrorVideo.prepare(
                    annexB: frame.annexB, keyframe: frame.keyframe, remembered: remembered)
                if prepared.parameterSets != nil { remembered = prepared.parameterSets }
                bytes += prepared.frame.count
            }
        }
        report("1 整理成线上的样子（去分隔符 / 补充信息、起始码四字节、关键帧参数集打头）", clip: clip, result)
        if bytes == 0 { print("    （整理出来是空的：码流不对）") }
    }

    // MARK: - 第 2 段：会话整段

    private static func session(_ clip: Clip) async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: SystemClock(), random: SystemRandom(), fabric: fabric)
        let car = LeanCar(fabric, width: clip.width, height: clip.height)
        // 判活关掉（这台车机不发心跳）；不留再次邀请前的冷却。别的照产品的默认值。
        let sink = EasyConnReverseSink(livenessTimeout: nil, inviteCooldown: nil)
        let peer = DiscoveredPeer(id: LeanCar.endpoint, name: "bench", sinkID: sink.id)
        let session = try await sink.connect(to: peer, env: env)
        let negotiated = session.negotiated
        guard negotiated.width == clip.width, negotiated.height == clip.height else {
            throw ToolError(
                "协商出来的尺寸 \(negotiated.width)×\(negotiated.height) 和码流的 \(clip.width)×\(clip.height) "
                    + "不一样：宿不发尺寸对不上的画面，量不了")
        }

        let before = BenchAllocations.now()
        let cpuStart = BenchTiming.processCPUSeconds()
        let wallStart = ProcessInfo.processInfo.systemUptime
        for (index, frame) in clip.frames.enumerated() {
            try await session.send(.video(frame))
            // 这一帧被车机取走了才交下一帧。
            guard await car.waitForFrame(index + 1) else {
                throw ToolError("第 \(index + 1) 帧没有到车机（视频口断了）")
            }
        }
        var result = BenchTiming()
        result.wall = ProcessInfo.processInfo.systemUptime - wallStart
        result.cpu = BenchTiming.processCPUSeconds() - cpuStart
        result.allocations = BenchAllocations.since(before)

        let received = car.received
        await session.teardown()
        report("2 会话整段（send → 整理 → 核对尺寸 → 排队 → 按拉帧请求发出去）", clip: clip, result)
        let ratio = Double(received.bytes) / Double(max(clip.totalBytes, 1))
        print(
            "    车机收到 \(received.frames) 帧、\(received.bytes) 字节（是交进去的 \(benchFixed(ratio, 3)) 倍），"
                + "其中空帧 \(received.empty) 个")
    }

    private static func report(_ name: String, clip: Clip, _ timing: BenchTiming) {
        let frames = Double(clip.frames.count)
        var line = "\(name)\n    处理器 \(benchFixed(timing.cpu * 1_000_000 / frames, 1)) 微秒/帧"
        line += "（\(benchFixed(timing.cpu * 1e9 / Double(max(clip.totalBytes, 1)), 2)) 纳秒/字节）"
        line += "，吞吐 \(benchFixed(frames / max(timing.wall, 1e-9), 0)) 帧/秒"
        line += "（\(benchFixed(clip.megabytes / max(timing.wall, 1e-9), 0)) MiB/秒）"
        if let allocations = timing.allocations {
            line += "\n    分配 \(benchFixed(Double(allocations.calls) / frames, 1)) 次/帧，"
            line += "要了 \(benchFixed(Double(allocations.bytes) / frames / 1024, 1)) KiB/帧"
            line += "（一帧大小的 \(benchFixed(Double(allocations.bytes) / Double(max(clip.totalBytes, 1)), 2)) 倍）"
            if let big = allocations.big {
                line += "；其中 4 KiB 以上的大块 \(benchFixed(Double(big.calls) / frames, 2)) 次/帧"
            }
        }
        print(line)
    }
}

// MARK: - 码流

/// 一段现成的码流，切成一帧一帧的（Annex-B，内容源交给宿的就是这个样子）。
private struct Clip {
    let frames: [VideoFrame]
    let keyframes: Int
    /// 码流自己写的编码尺寸（宏块对齐过的）。车机照这个尺寸要画面，宿才肯发。
    let width: Int
    let height: Int

    var totalBytes: Int { frames.reduce(0) { $0 + $1.annexB.count } }
    var megabytes: Double { Double(totalBytes) / 1_048_576 }
    var averageBytes: Int { totalBytes / max(frames.count, 1) }
    var largestBytes: Int { frames.map(\.annexB.count).max() ?? 0 }

    init(contentsOf path: String, repeats: Int) throws {
        guard let bytes = FileManager.default.contents(atPath: path) else { throw ToolError("读不到 \(path)") }
        var splitter = H264AccessUnitSplitter()
        let units = splitter.append(bytes) + splitter.finish()
        guard let first = units.first else { throw ToolError("\(path) 里没有切出一帧画面") }
        let wire = EasyConnMirrorVideo.wireFrame(annexB: first.annexB)
        // 从首帧参数集读出编码尺寸（与 `EasyConnFirstFrameCheck` 一致）。
        guard let size = EasyConnFirstFrameCheck.codedSize(firstFrame: wire) else {
            throw ToolError("第一帧里读不出编码尺寸（没有序列参数集？）")
        }
        (width, height) = (size.width, size.height)
        let once = units.map {
            VideoFrame(codec: .h264, annexB: $0.annexB, ptsNanos: 0, keyframe: $0.isKeyframe)
        }
        frames = Array((0..<repeats).map { _ in once }.joined())
        keyframes = units.filter(\.isKeyframe).count * repeats
    }
}

// MARK: - 只会握手和拉帧的车机

/// 应答邀请、照真车的次序把四条连接建起来、走完握手，然后在视频口上一帧接一帧地拉。帧体不留、不解：
/// 只数到了几帧、多少字节。
private final class LeanCar: @unchecked Sendable {
    static let endpoint = "car:10930"

    private let fabric: InMemoryFabric
    private let size: (width: Int, height: Int)
    private let lock = NSLock()
    private var frames = 0
    private var bytes = 0
    private var empty = 0
    private var ended = false
    private var waiters: [(count: Int, continuation: CheckedContinuation<Bool, Never>)] = []

    init(_ fabric: InMemoryFabric, width: Int, height: Int) {
        self.fabric = fabric
        size = (width, height)
        fabric.serve(TransportEndpoint(Self.endpoint)) { invite in
            Task { await self.answer(invite) }
        }
    }

    var received: (frames: Int, bytes: Int, empty: Int) { lock.withLock { (frames, bytes, empty) } }

    /// 等到车机一共收到这么多帧。视频口先断了返回 false。
    func waitForFrame(_ count: Int) async -> Bool {
        await withCheckedContinuation { continuation in
            let answer = lock.withLock { () -> Bool? in
                if frames >= count { return true }
                if ended { return false }
                waiters.append((count, continuation))
                return nil
            }
            if let answer { continuation.resume(returning: answer) }
        }
    }

    private func answer(_ invite: any Transport) async {
        _ = try? await ChannelReader(invite).nextBusiness()
        try? await invite.send(EasyConnFraming.business(0x7000_0011, Data(#"{"status":true}"#.utf8)))
        await invite.close()
        guard let c2p = try? await fabric.connect(to: TransportEndpoint("phone:10922")) else { return }
        let c2pReader = ChannelReader(c2p)
        try? await c2p.send(EasyConnFraming.business(0x10000))
        _ = try? await c2pReader.nextBusiness()
        try? await c2p.send(EasyConnFraming.business(0x10010, Data("{}".utf8)))
        _ = try? await c2pReader.nextBusiness()
        guard let p2c = try? await fabric.connect(to: TransportEndpoint("phone:10922")) else { return }
        let p2cReader = ChannelReader(p2c)
        try? await p2c.send(EasyConnFraming.business(0x20000))
        _ = try? await p2cReader.nextBusiness()
        // 业务口上手机之后发来的东西读掉就行。
        Task { await c2pReader.drainUntilClosed() }
        Task { await p2cReader.drainUntilClosed() }
        guard let ctrl = try? await fabric.connect(to: TransportEndpoint("phone:10711")) else { return }
        let ctrlReader = ChannelReader(ctrl)
        let config = EasyConnCapture.encode(EasyConnCapture.Config(width: size.width, height: size.height))
        for command in [(UInt32(0x10), config), (UInt32(0x40), Data()), (UInt32(0x70), Data())] {
            try? await ctrl.send(EasyConnFraming.control(command.0, command.1))
            _ = try? await ctrlReader.nextControl()
        }
        Task { await ctrlReader.drainUntilClosed() }
        guard let media = try? await fabric.connect(to: TransportEndpoint("phone:10710")) else { return }
        await pull(media)
    }

    /// 一帧接一帧地拉：发一个拉帧请求，把「四字节小端长度 + 帧体」读完，再发下一个。只数字节，不留。
    private func pull(_ media: any Transport) async {
        let request = EasyConnFraming.control(0x72)
        try? await media.send(request)
        var header: [UInt8] = []
        var left = 0  // 这一帧的帧体还差多少字节
        var size = 0
        for await chunk in media.incoming {
            var index = chunk.startIndex
            while index < chunk.endIndex {
                if left == 0 {
                    header.append(chunk[index])
                    index += 1
                    guard header.count == 4 else { continue }
                    size = Int(header[0]) | Int(header[1]) << 8 | Int(header[2]) << 16 | Int(header[3]) << 24
                    header.removeAll(keepingCapacity: true)
                    left = size
                    if size == 0 {
                        note(frame: nil)
                        try? await media.send(request)
                    }
                } else {
                    let take = min(left, chunk.endIndex - index)
                    index += take
                    left -= take
                    if left == 0 {
                        note(frame: size)
                        try? await media.send(request)
                    }
                }
            }
        }
        let waiting = lock.withLock { () -> [(count: Int, continuation: CheckedContinuation<Bool, Never>)] in
            ended = true
            defer { waiters = [] }
            return waiters
        }
        for waiter in waiting { waiter.continuation.resume(returning: false) }
    }

    /// 到了一帧（`nil` 是空帧）。
    private func note(frame size: Int?) {
        let ready = lock.withLock { () -> [(count: Int, continuation: CheckedContinuation<Bool, Never>)] in
            guard let size else {
                empty += 1
                return []
            }
            frames += 1
            bytes += size
            let ready = waiters.filter { $0.count <= frames }
            waiters.removeAll { $0.count <= frames }
            return ready
        }
        for waiter in ready { waiter.continuation.resume(returning: true) }
    }
}
