import BrowserReceiver
import CastLinkCore
import CastLinkPorts
import EasyConnProtocol
import EasyConnSink
import Foundation
import Simulation
import XCTest

/// 把接收端包一层，记下它交出来的每一条会话：收尾之后会话对象必须被释放。
/// 还活着，就是有任务、定时器或闭包攥着它不放。
private struct WatchedSink: ProjectionSink {
    let inner: any ProjectionSink
    let watch: ReleaseWatch
    let label: String

    var id: SinkID { inner.id }
    var capabilities: SinkCapabilities { inner.capabilities }
    func discover(env: RuntimeEnv) -> AsyncStream<DiscoveredPeer> { inner.discover(env: env) }

    func connect(to peer: DiscoveredPeer, env: RuntimeEnv) async throws -> any SinkSession {
        let session = try await inner.connect(to: peer, env: env)
        watch.watch(session as AnyObject, "\(label)的一条会话")
        return session
    }
}

/// 一台连不上的车机（`testEasyConnConnectsThatFailOnTheirOwnLeaveNothingBehind`）：直接在链路上照着写，每一种
/// 都停在握手很靠前的地方。
private final class UnreachableCar: @unchecked Sendable {
    enum Kind: CaseIterable {
        /// 邀请口没人听。
        case absent
        /// 收到邀请，回「不接」。
        case refuses
        /// 应了邀请，之后一条都不连回来。
        case acceptsAndNeverCallsBack
        /// 连回第一条业务口，发了开头那一句，之后不出声、连接留着。
        case callsBackAndGoesQuiet
        /// 连回第一条业务口，发了开头那一句就关掉。
        case callsBackAndHangsUp

        /// 这一种连不上，这一次投屏该以哪一种错收场。
        func isTheEndingOf(_ error: (any Error)?) -> Bool {
            guard let error else { return false }
            switch (self, error) {
            case (.absent, TransportError.refused),
                (.refuses, ProtocolError.authenticationFailed),
                (.acceptsAndNeverCallsBack, SinkConnectError.invitedButNoCallback),
                (.callsBackAndGoesQuiet, ProtocolError.timedOut),
                (.callsBackAndHangsUp, TransportError.closed):
                return true
            default:
                return false
            }
        }
    }

    private let kind: Kind
    private let wire: InMemoryFabric
    private let lock = NSLock()
    private var listener: (any TransportListener)?
    private var links: [any Transport] = []

    init(_ kind: Kind, wire: InMemoryFabric) {
        self.kind = kind
        self.wire = wire
    }

    func start() throws {
        guard kind != .absent else { return }
        let listener = try wire.listen(on: TransportEndpoint("car:10930"))
        lock.withLock { self.listener = listener }
        Task {
            for await invite in listener.connections {
                Task { await self.answer(invite) }
            }
        }
    }

    private func keep(_ link: any Transport) { lock.withLock { links.append(link) } }

    private func answer(_ invite: any Transport) async {
        keep(invite)
        // 等邀请到了再答。
        var incoming = invite.incoming.makeAsyncIterator()
        guard await incoming.next() != nil else { return }
        guard kind != .refuses else {
            try? await invite.send(EasyConnFraming.business(0x7000_0012))
            await invite.close()
            return
        }
        try? await invite.send(EasyConnFraming.business(0x7000_0011, Data("{}".utf8)))
        await invite.close()
        guard kind != .acceptsAndNeverCallsBack else { return }
        guard let c2p = try? await wire.connect(to: TransportEndpoint("phone:10922")) else { return }
        keep(c2p)
        try? await c2p.send(EasyConnFraming.business(0x10000))
        if kind == .callsBackAndHangsUp { await c2p.close() }
    }

    /// 车机下线：监听口和它手上的连接都关掉。
    func shutdown() async {
        let (listener, links) = lock.withLock { (self.listener, self.links) }
        await listener?.close()
        for link in links { await link.close() }
    }
}

/// 这个进程此刻的线程数与常驻内存（Linux 上从 /proc 读；别的平台读不到，返回 nil）。
private func processFootprint() -> (threads: Int, residentBytes: Int)? {
    guard let status = try? String(contentsOfFile: "/proc/self/status", encoding: .utf8) else { return nil }
    func field(_ name: String) -> Int? {
        for line in status.split(separator: "\n") where line.hasPrefix(name + ":") {
            return Int(line.split(whereSeparator: { $0 == " " || $0 == "\t" }).dropFirst().first ?? "")
        }
        return nil
    }
    guard let threads = field("Threads"), let residentKB = field("VmRSS") else { return nil }
    return (threads, residentKB * 1024)
}

/// 资源释放：各种场景轮着来，连跑 200 轮（平时 40 轮，`StressRounds`）。
///
/// 每一轮收尾之后：产品这一侧的监听口、连接、挂着的发送、排队的数据、定时器全部为 0；
/// 这一轮用过的会话对象、内容源对象都已释放。跑完，线程数不涨，常驻内存不成比例地涨。
///
/// 轮数：每一轮收尾后的那几样清点是确定的——每轮都漏的东西第一轮就红，和轮数无关。靠轮数的是最后那一下
/// 「线程、内存涨没涨」：平时 40 轮只抓得到每轮漏一个线程、或者每轮漏近 1 MB 的；每轮漏得少的要 200 轮才显出来，
/// 定期开着全轮数跑。
final class ResourceSoakTests: XCTestCase {
    private static let rounds = StressRounds.count(full: 200, quick: 40)
    /// 线程数、内存从哪一轮起算：前五分之一让各种一次性的初始化（线程池、缓存）先做完。
    private static let baselineRound = rounds / 5

    /// 线程数、内存在起算的那一轮（全轮数时是第 40 轮）和最后各取一次。
    /// 线程池的大小本来就会上下浮动几个（实测 ±4），所以留 8 个的余量：每轮漏一个线程的话，后面那些轮会涨几十上百个。
    private func assertNoGrowth(
        from baseline: (threads: Int, residentBytes: Int)?, _ what: String, file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard let baseline, let now = processFootprint() else { return }
        print(
            "\(what)：线程 \(baseline.threads) → \(now.threads)，"
                + "常驻内存 \(baseline.residentBytes / 1_048_576) → \(now.residentBytes / 1_048_576) MB"
                + "（第 \(Self.baselineRound) 轮 → 最后）"
        )
        XCTAssertLessThanOrEqual(
            now.threads, baseline.threads + 8, "\(what)：线程数从 \(baseline.threads) 涨到 \(now.threads)",
            file: file, line: line)
        let grown = now.residentBytes - baseline.residentBytes
        XCTAssertLessThan(
            grown, 24 * 1024 * 1024,
            "\(what)：常驻内存从 \(baseline.residentBytes / 1_048_576) MB 涨到 \(now.residentBytes / 1_048_576) MB",
            file: file, line: line)
    }

    // MARK: 亿连

    func testEasyConnTwoHundredRoundsLeaveNothingBehind() async throws {
        let sessions = ReleaseWatch()
        let sources = ReleaseWatch()
        var baseline: (threads: Int, residentBytes: Int)?
        var reconnected = 0

        /// 一轮。它返回之后，这一轮里用过的东西都该没人拿着了。
        func runRound(_ round: Int, _ what: String) async throws {
            let world = FaultWorld(seed: UInt64(round) + 1)
            let car = ScriptedEasyConnCar(fabric: world.wire)
            try car.start()
            let sink = WatchedSink(
                inner: EasyConnReverseSink(
                    handshakeTimeoutNanos: 30_000_000_000, pullHoldNanos: 5_000_000,
                    livenessTimeout: .milliseconds(400),
                    inviteCooldown: .milliseconds(5)),
                watch: sessions, label: what)
            let peer = DiscoveredPeer(id: "car:10930", name: "scripted", sinkID: sink.id)

            if round % 5 == 2 {
                // 握手到一半喊停。
                let source = ScriptedSource()
                sources.watch(source, "\(what)的内容源")
                let env = world.env
                let run = Outcome {
                    try await SessionCoordinator().run(source: source, sink: sink, peer: peer, env: env)
                }
                try await Task.sleep(nanoseconds: UInt64.random(in: 0...6_000_000))
                run.cancel()
                await source.stop()
                try await waitUntil("\(what)：喊停后收尾", timeoutSeconds: 10) { run.isDone }
            } else {
                let running = try await FaultScenarios.startStreaming(
                    world: world, receiver: car, sink: sink, peer: peer)
                sources.watch(running.source, "\(what)的内容源")
                try await waitUntil("\(what)：车机收到 5 帧") { (car.latestFrames?.count ?? 0) >= 5 }
                switch round % 5 {
                case 1:
                    // 车机断电，等重连上再停。
                    let before = car.sessionCount
                    await car.powerOff()
                    try await FaultScenarios.assertPictureRecovers(car, afterSessions: before, what)
                    reconnected += 1
                case 3:
                    // 视频通道被复位，等重连上再停。
                    let before = car.sessionCount
                    let media = try XCTUnwrap(world.faults.links(.accepted("phone:10710", ordinal: 0)).first)
                    await media.cut(.reset)
                    try await FaultScenarios.assertPictureRecovers(car, afterSessions: before, what)
                    reconnected += 1
                case 4:
                    // 手指按着的时候停。
                    await car.sendTouch(type: 2, x: 476, y: 168)
                    let source = running.source
                    try await waitUntil("\(what)：按下回注到内容源") { source.heldSlots == [0] }
                default:
                    break
                }
                try await FaultScenarios.stop(running)
            }
            await car.shutdown()
            await world.assertNothingLeftBehind(what)
        }

        for round in 0..<Self.rounds {
            let what = "亿连第 \(round) 轮"
            try await runRound(round, what)
            await sessions.assertAllReleased(what)
            await sources.assertAllReleased(what)
            if round == Self.baselineRound { baseline = processFootprint() }
        }
        XCTAssertEqual(reconnected, Self.rounds / 5 * 2, "其中这么多轮是断线重连之后才停的")
        assertNoGrowth(from: baseline, "亿连 \(Self.rounds) 轮")
    }

    /// 自己连不上的那几种轮着来：车机不在、拒绝邀请、应了邀请不回连、回连一条就不出声、回连一条打个招呼就全关。
    ///
    /// 上面那一条长跑的都是「连上了再停、握手到一半喊停、断了重连」。手机上自动连接对着一台连不上的车机会一遍
    /// 一遍地试，没人喊停——每一遍自己失败、自己收场之后，同样得什么都不剩：内容源对象放掉，监听口、连接、
    /// 定时器、连通性订阅清零，线程和内存不随轮数涨。
    func testEasyConnConnectsThatFailOnTheirOwnLeaveNothingBehind() async throws {
        let sessions = ReleaseWatch()
        let sources = ReleaseWatch()
        var baseline: (threads: Int, residentBytes: Int)?

        func runRound(_ round: Int, _ what: String) async throws {
            let world = FaultWorld(seed: UInt64(round) + 1)
            let kind = UnreachableCar.Kind.allCases[round % UnreachableCar.Kind.allCases.count]
            let car = UnreachableCar(kind, wire: world.wire)
            try car.start()
            // 握手时限压到 80 毫秒：不回连、不出声的那两种靠它收场。
            let sink = WatchedSink(
                inner: EasyConnReverseSink(
                    handshakeTimeoutNanos: 80_000_000, pullHoldNanos: 5_000_000,
                    livenessTimeout: .milliseconds(400),
                    inviteCooldown: .milliseconds(5)),
                watch: sessions, label: what)
            let peer = DiscoveredPeer(id: "car:10930", name: "unreachable", sinkID: sink.id)
            let source = ScriptedSource()
            sources.watch(source, "\(what)的内容源")
            let env = world.env
            let run = Outcome {
                try await SessionCoordinator().run(
                    source: source, sink: sink, peer: peer, env: env, maxReconnects: 0,
                    backoff: .milliseconds(5))
            }
            try await waitUntil("\(what)（\(kind)）：这一次自己收场", timeoutSeconds: 20) { run.isDone }
            // 各是各的收场：不是这一种，就是这一轮没走到想走的那条路。
            XCTAssertTrue(
                kind.isTheEndingOf(run.error),
                "\(what)（\(kind)）：不是这一种连不上该有的收场：\(String(describing: run.error))")
            await source.stop()
            await car.shutdown()
            await world.assertNothingLeftBehind("\(what)（\(kind)）")
        }

        for round in 0..<Self.rounds {
            let what = "亿连连不上第 \(round) 轮"
            try await runRound(round, what)
            await sessions.assertAllReleased(what)
            await sources.assertAllReleased(what)
            if round == Self.baselineRound { baseline = processFootprint() }
        }
        assertNoGrowth(from: baseline, "亿连连不上 \(Self.rounds) 轮")
    }

    // MARK: 浏览器

    func testBrowserTwoHundredRoundsLeaveNothingBehind() async throws {
        let sessions = ReleaseWatch()
        let sources = ReleaseWatch()
        var baseline: (threads: Int, residentBytes: Int)?

        func runRound(_ round: Int, _ what: String) async throws {
            let world = FaultWorld(seed: UInt64(round) + 1)
            var configuration = BrowserHTTPListener.Configuration()
            configuration.additionalHosts = ["phone"]
            configuration.requestHeadTimeout = .milliseconds(300)
            let sink = WatchedSink(
                inner: BrowserReceiverSink.http(
                    port: 8080, bind: "phone",
                    preferred: NegotiatedFormat(
                        width: 1280, height: 720, fps: 30, videoCodec: .h264, hasAudio: true),
                    configuration: configuration),
                watch: sessions, label: what)
            let source = ScriptedSource(audio: true)
            sources.watch(source, "\(what)的内容源")
            let log = SessionLog()
            let env = world.env
            let peer = DiscoveredPeer(id: "browser-receiver", name: "browser", sinkID: sink.id)
            let run = Outcome {
                try await SessionCoordinator().run(
                    source: source, sink: sink, peer: peer, env: env, onEvent: { log.record($0) })
            }
            try await waitUntil("\(what)：开始推流") { log.count("streaming") >= 1 || run.isDone }
            XCTAssertNil(run.error, what)
            source.startTicking(audio: true)
            let viewers = ScriptedBrowserViewers(fabric: world.wire)

            switch round % 4 {
            case 0:
                // 一位观众看一会儿。
                let viewer = try await viewers.join()
                try await waitUntil("\(what)：观众收到 5 帧") { await viewers.frames(viewer).count >= 5 }
            case 1:
                // 观众掉线（不发关闭帧）再回来。
                let first = try await viewers.join()
                try await waitUntil("\(what)：观众收到 5 帧") { await viewers.frames(first).count >= 5 }
                await viewers.drop(first)
                let back = try await viewers.join()
                try await waitUntil("\(what)：回来的观众收到 5 帧") { await viewers.frames(back).count >= 5 }
            case 2:
                // 两位观众，其中一位在点屏幕。
                let watching = try await viewers.join()
                let tapping = try await viewers.join()
                await viewers.browser(tapping).sendTouch(id: 1, x: 0.5, y: 0.5)
                try await waitUntil("\(what)：按下回注到内容源") { source.heldSlots == [0] }
                try await waitUntil("\(what)：观众收到 5 帧") { await viewers.frames(watching).count >= 5 }
            default:
                // 没有观众就停。
                break
            }
            run.cancel()
            await source.stop()
            try await waitUntil("\(what)：喊停后收尾", timeoutSeconds: 10) { run.isDone }
            await viewers.shutdown()
            await world.assertNothingLeftBehind(what)
        }

        for round in 0..<Self.rounds {
            let what = "浏览器第 \(round) 轮"
            try await runRound(round, what)
            await sessions.assertAllReleased(what)
            await sources.assertAllReleased(what)
            if round == Self.baselineRound { baseline = processFootprint() }
        }
        assertNoGrowth(from: baseline, "浏览器 \(Self.rounds) 轮")
    }
}
