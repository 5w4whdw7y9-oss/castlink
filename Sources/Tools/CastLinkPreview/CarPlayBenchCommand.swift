import CarPlayCrypto
import CarPlayLoopback
import CarPlayScreenStream
import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import SystemRuntime
import VideoFraming

/// `castlink-preview bench-carplay`：量车载界面这条路上**画面每一帧的开销**——从「画面口收到一块字节」到
/// 「这一帧交给接收端」。回放的是一段现成的 H.264 码流（`--h264`），按仿真基准格式封好：开流时一条参数集记录，
/// 之后每帧一条加密记录（长度前缀的 NAL，基准测试中将每帧的参数集剥离以统一测补齐开销）。封是手机的活，在计时之前做完，不算在里面。
///
/// 分三段量，一段比一段长：
/// 1. 只有解包：`ScreenStream.append`（攒字节、拆记录、解密、长度前缀换成起始码）。
/// 2. 内容源整段：手机连进来（内存网络）→ 画面口 → 解包 → 认帧、补参数集 → 帧流。
/// 3. 再到接收端：内容源 → 编排器 → 接收端的 `send`（接收端只数数）。
///
/// 每段报：每帧占多少处理器时间、每秒能过多少帧。垫了 `Tools/bench/malloc-count.so`（`LD_PRELOAD`）的话，
/// 再报每帧分配几次内存、一共要了多少字节——后一个数除以一帧的大小，大致就是这一帧被整个拷了几遍。
///
/// 要用发布构建来量，整套跑法在 `Tools/bench/carplay-picture.sh`。
enum CarPlayBenchCommand {
    static func run(_ raw: [String]) async throws {
        let arguments = try Arguments(
            raw, valueOptions: ["h264", "chunk", "repeat", "stage"], flagOptions: [])
        guard let path = arguments.string("h264") else {
            throw ToolError("要给 --h264 <Annex-B 码流文件>（用 Tools/bench/carplay-picture.sh 会现编一段 1080p60 的）")
        }
        let chunk = try arguments.int("chunk", default: 65536, in: 64...8_000_000)
        let repeats = try arguments.int("repeat", default: 1, in: 1...1000)
        let only = arguments.string("stage")

        let clip = try Clip(contentsOf: path, repeats: repeats)
        print(
            "码流：\(clip.pictures.count) 帧（其中关键帧 \(clip.keyframes) 个），画面一共 \(benchFixed(clip.megabytes, 1)) MiB，"
                + "平均每帧 \(clip.averageBytes) 字节，最大 \(clip.largestBytes) 字节；每次交给解包 \(chunk) 字节")
        print("每帧开销 = 进程的处理器时间 / 帧数；吞吐按墙钟算。" + (BenchAllocations.isCounting ? "" : "（没有垫分配计数，不报分配次数）") + "\n")

        if only == "parts" { try parts(clip) }
        if only == nil || only == "unpack" { try unpack(clip, chunk: chunk) }
        if only == nil || only == "source" { try await source(clip, chunk: chunk, throughCoordinator: false) }
        if only == nil || only == "sink" { try await source(clip, chunk: chunk, throughCoordinator: true) }
    }

    // MARK: - 第 1 段：只有解包

    private static func unpack(_ clip: Clip, chunk: Int) throws {
        let secret = Data((0..<32).map { UInt8($0 &* 7 &+ 3) })
        let connectionID: UInt64 = 0x8123_4567_89AB_CDEF
        let wire = try clip.wire(key: Clip.streamKey(secret: secret, connectionID: connectionID))
        let pieces = Clip.cut(wire, every: chunk)
        let stream = ScreenStream(sharedSecret: secret, connectionID: connectionID)
        var units = 0
        var failure: (any Error)?
        let result = BenchTiming.measure {
            do {
                for piece in pieces { units += try stream.append(piece).count }
            } catch {
                failure = error
            }
        }
        if let failure { throw failure }
        guard units == clip.pictures.count + 1 else {
            throw ToolError("解包出来 \(units) 个单元，应当是 \(clip.pictures.count) 帧加一条参数集")
        }
        report("1 解包（攒字节、拆记录、解密、换起始码）", clip: clip, result)
    }

    // MARK: - 细分：解包里的两步单独量（`--stage parts`）

    /// 解包里的两步各自单独量，好知道第 1 段的时间和内存花在哪：只解密、只把长度前缀换成起始码。
    /// 第 1 段减去这两步，剩下的是攒字节、拆记录。两步用的都是解包实际调的那个函数。
    private static func parts(_ clip: Clip) throws {
        let key = Clip.streamKey(secret: Data((0..<32).map { UInt8($0 &* 7 &+ 3) }), connectionID: 1)
        // 每帧一条记录，备好头和连成一块的「随机数 + 密文 + 校验」（解包时这一块是在缓冲里就地凑出来的）。
        let records = try clip.pictures.enumerated().map { index, picture -> (header: Data, sealed: Data) in
            let record = try VirtualCarPlayPhone.sealedRecord(picture, counter: UInt64(index), key: key)
            var sealed = Data(count: 4)
            var value = UInt64(index)
            for _ in 0..<8 {
                sealed.append(UInt8(truncatingIfNeeded: value))
                value >>= 8
            }
            sealed.append(record.dropFirst(ScreenStream.headerSize))
            return (Data(record.prefix(ScreenStream.headerSize)), sealed)
        }
        var failure: (any Error)?
        var opened = 0
        let decrypt = BenchTiming.measure {
            do {
                for record in records {
                    opened +=
                        try CarPlayCrypto.chachaPolyOpen(
                            key: key, combined: record.sealed, aad: record.header
                        )
                        .count
                }
            } catch {
                failure = error
            }
        }
        if let failure { throw failure }
        guard opened == clip.totalBytes else { throw ToolError("解密出来的字节数对不上") }
        report("细分 a 只解密（ChaCha20-Poly1305）", clip: clip, decrypt)

        // 每帧各备一份自己独占的明文（就地改写要的就是独占；备的这一遍不算在内）。
        var plains = clip.pictures.map { Data([UInt8]($0)) }
        var converted = 0
        let convert = BenchTiming.measure {
            do {
                for index in plains.indices {
                    try AnnexB.convertAvccToAnnexBInPlace(&plains[index])
                    converted += plains[index].count
                }
            } catch {
                failure = error
            }
        }
        if let failure { throw failure }
        guard converted == clip.totalBytes else { throw ToolError("换起始码之后的字节数对不上") }
        report("细分 b 只把长度前缀换成起始码（就地改写）", clip: clip, convert)
    }

    // MARK: - 第 2、3 段：内容源整段 / 再经编排器到接收端

    private static func source(_ clip: Clip, chunk: Int, throughCoordinator: Bool) async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: SystemClock(), random: SystemRandom(), fabric: fabric)
        let accessory = CarPlayCrypto.generateEd25519()
        let controller = CarPlayCrypto.generateEd25519()
        let controllerID = Data("bench-phone".utf8)
        let source = CarPlayLoopbackSource(
            accessoryID: Data("castlink-bench".utf8), accessoryLTSK: accessory.privateKey,
            accessoryLTPK: accessory.publicKey, knownControllers: [controllerID: controller.publicKey])
        let phone = VirtualCarPlayPhone(
            controllerID: controllerID, controllerLTSK: controller.privateKey,
            accessoryLTPK: accessory.publicKey,
            streamConnectionID: 0x8123_4567_89AB_CDEF)
        let format = NegotiatedFormat(width: 1920, height: 1080, fps: 60, videoCodec: .h264, hasAudio: false)
        let expected = clip.pictures.count + 1  // 加上开流时那一条参数集

        // 接收端：只数收到了几帧画面。直接读帧流的那一段没有它。
        let counter = FrameCounter()
        var coordinator: Task<Void, Never>?
        var frames: AsyncStream<MediaFrame>?
        if throughCoordinator {
            let sink = CountingSink(format: format, counter: counter)
            let peer = DiscoveredPeer(id: "bench-sink", name: "bench", sinkID: sink.id)
            coordinator = Task {
                try? await SessionCoordinator().run(
                    source: source, sink: sink, peer: peer, env: env, maxReconnects: 0)
            }
            // 编排器把内容源起起来（四个口听上）之后手机才连得上。
            while source.listeningPorts == nil { try await Task.sleep(nanoseconds: 1_000_000) }
        } else {
            frames = try await source.start(prefer: format, env: env)
        }

        // 握手（验证、SETUP、RECORD）不算在里面；封好的字节也在计时之前备好。
        let ticket = try await phone.call(env: env, host: "carplay-receiver")
        let pieces = Clip.cut(try clip.wire(key: ticket.key), every: chunk)
        let media = try await fabric.connect(to: ticket.endpoint)

        let before = BenchAllocations.now()
        let cpuStart = BenchTiming.processCPUSeconds()
        let wallStart = ProcessInfo.processInfo.systemUptime
        let feeder = Task {
            for piece in pieces { try? await media.send(piece) }
        }
        if let frames {
            var seen = 0
            for await frame in frames {
                if case .video = frame { seen += 1 }
                if seen == expected { break }
            }
        } else {
            while counter.count < expected { await Task.yield() }
        }
        var result = BenchTiming()
        result.wall = ProcessInfo.processInfo.systemUptime - wallStart
        result.cpu = BenchTiming.processCPUSeconds() - cpuStart
        result.allocations = BenchAllocations.since(before)
        await feeder.value

        coordinator?.cancel()
        await source.stop()
        await coordinator?.value
        await media.close()
        await phone.hangUp()
        report(
            throughCoordinator
                ? "3 再经编排器到接收端的 send（接收端只数数）" : "2 内容源整段（画面口 → 解包 → 认帧、补参数集 → 帧流）",
            clip: clip, result)
    }

    // MARK: - 计量（量的办法在 `BenchMeasuring.swift`，和别的基准共用）

    private static func report(_ name: String, clip: Clip, _ timing: BenchTiming) {
        let frames = Double(clip.pictures.count)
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

// MARK: - 码流：切帧、照手机的样子封

/// 一段现成的码流，切成一帧一帧的，并能照手机在画面口上发的样子封成字节。
private struct Clip {
    /// 每一帧：长度前缀的 NAL（4 字节大端），基准测试里剥掉参数集以统一按不带参数集的关键帧构造输入。
    let pictures: [Data]
    let keyframes: Int
    let sps: Data
    let pps: Data

    var totalBytes: Int { pictures.reduce(0) { $0 + $1.count } }
    var megabytes: Double { Double(totalBytes) / 1_048_576 }
    var averageBytes: Int { totalBytes / max(pictures.count, 1) }
    var largestBytes: Int { pictures.map(\.count).max() ?? 0 }

    init(contentsOf path: String, repeats: Int) throws {
        guard let bytes = FileManager.default.contents(atPath: path) else { throw ToolError("读不到 \(path)") }
        var splitter = H264AccessUnitSplitter()
        let units = splitter.append(bytes) + splitter.finish()
        guard let first = units.first else { throw ToolError("\(path) 里没有切出一帧画面") }
        let leading = try AnnexB.units(in: first.annexB)
        guard let sps = leading.first(where: { ($0.first ?? 0) & 0x1F == 7 }),
            let pps = leading.first(where: { ($0.first ?? 0) & 0x1F == 8 })
        else { throw ToolError("第一帧里没有参数集（SPS / PPS）") }
        self.sps = sps
        self.pps = pps
        let once = try units.map { unit -> Data in
            let nals = try AnnexB.units(in: unit.annexB).filter { nal in
                // 基准测试里参数集只在开流的那条记录里发送，帧体中剥离 SPS/PPS/AUD 以统一测接收端补齐开销。
                ![7, 8, 9].contains((nal.first ?? 0) & 0x1F)
            }
            return try AnnexB.annexBToAvcc(NALInspector.annexB(nals))
        }
        pictures = Array((0..<repeats).map { _ in once }.joined())
        keyframes = units.filter(\.isKeyframe).count * repeats
    }

    /// 画面这一路的密钥（和接收端从同一个共享密钥、同一个流号派生出来的一样）。
    static func streamKey(secret: Data, connectionID: UInt64) -> Data {
        CarPlayCrypto.hkdfSHA512(
            ikm: secret, salt: Data("DataStream-Salt\(connectionID)".utf8),
            info: Data("DataStream-Output-Encryption-Key".utf8), count: 32)
    }

    /// 画面口上的全部字节：一条参数集记录，然后每帧一条加密记录。
    func wire(key: Data) throws -> Data {
        var wire = VirtualCarPlayPhone.configRecord(sps: sps, pps: pps)
        wire.reserveCapacity(totalBytes + pictures.count * 144 + wire.count)
        for (index, picture) in pictures.enumerated() {
            wire.append(try VirtualCarPlayPhone.sealedRecord(picture, counter: UInt64(index), key: key))
        }
        return wire
    }

    /// 切成一块一块的（真的连接每次最多读 64 KiB）。
    static func cut(_ wire: Data, every chunk: Int) -> [Data] {
        stride(from: 0, to: wire.count, by: chunk).map { start in
            Data(wire[(wire.startIndex + start)..<(wire.startIndex + min(start + chunk, wire.count))])
        }
    }
}

// MARK: - 只数数的接收端

private final class FrameCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var videos = 0
    var count: Int { lock.withLock { videos } }
    func add() { lock.withLock { videos += 1 } }
}

private final class CountingSink: ProjectionSink, Sendable {
    let id = SinkID("bench.counting")
    let capabilities: SinkCapabilities
    private let format: NegotiatedFormat
    private let counter: FrameCounter

    init(format: NegotiatedFormat, counter: FrameCounter) {
        self.format = format
        self.counter = counter
        capabilities = SinkCapabilities(
            codecs: [format.videoCodec], maxWidth: format.width, maxHeight: format.height, maxFPS: format.fps,
            wantsAudio: false, sendsInput: false)
    }

    func discover(env: RuntimeEnv) -> AsyncStream<DiscoveredPeer> {
        let peer = DiscoveredPeer(id: "bench-sink", name: "bench", sinkID: id)
        return AsyncStream { continuation in
            continuation.yield(peer)
            continuation.finish()
        }
    }

    func connect(to peer: DiscoveredPeer, env: RuntimeEnv) async throws -> any SinkSession {
        Session(negotiated: format, counter: counter)
    }

    private final class Session: SinkSession, Sendable {
        let negotiated: NegotiatedFormat
        let inputEvents = AsyncStream<InputEvent> { _ in }
        private let counter: FrameCounter

        init(negotiated: NegotiatedFormat, counter: FrameCounter) {
            self.negotiated = negotiated
            self.counter = counter
        }

        func send(_ frame: MediaFrame) async throws {
            if case .video = frame { counter.add() }
        }

        func teardown() async {}
    }
}
