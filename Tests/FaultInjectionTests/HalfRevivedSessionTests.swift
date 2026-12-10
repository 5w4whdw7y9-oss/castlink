import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import EasyConnSink
import Foundation
import Simulation
import XCTest

/// 断网几秒又通了，可是各条连接不是一起活过来的。
///
/// 真网络上，断网期间没送到的数据要等发的那一头重传，而重传的间隔是逐次加倍的：数据发出之后
/// 0.21、0.63、1.47、3.15、6.51 秒各重传一次，再下一次要到 13.23 秒（测试台在真接收端一侧抓包量到的）。
/// 每条连接在途的那块数据是什么时候发的各不相同——画面口上是断网那一刻
/// 正在发的那一帧，控制口上是车机每秒一次的心跳，业务口上是车机的心跳或轮询——所以同一次断网之后：
/// 有的连接的某一次重传恰好落在网络恢复之后，它当场就活了；有的差几十毫秒错过了，要再等几秒。
///
/// 测试台上抓到的局面：控制口活过来了、每秒的心跳照常收发，画面口却还冻着。手机的判活那时是
/// 「任何一条通道有数据就算活着」，于是它以为一切正常，画面干等着。现在是各条通道各判各的、并且互相对照
/// （`EasyConnLiveness`）：别的通道刚收到过数据、说明网络是通的，而这条本该有数据的通道静默过了它的门槛，就不等了。
///
/// 手机的判活是「最后一个包之后满 6 秒」准点到。所以按断了多久分三段：
/// - 断 6 秒以上：网络回来之前手机已经拆了会话、在重连，没有「只活过来一部分」这回事；
/// - 断 3.2 秒以内：各条连接都赶得上发出后 3.15 秒的那一次重传，自己接上，不用重连；
/// - 中间这一段（3.2–6 秒）：错过 3.15 秒那一次的连接要等到 6.51 秒那一次。有别的连接先活过来，就是
///   「只活过来一部分」——画面口静默过了门槛（5 秒）手机就动手，只比干等它自己重传早一点；一条都没活过来，
///   手机等到 6 秒准点重连。
///
/// 这里把这几种局面摆成确定的：走真控制器、真的亿连宿（都是产品默认参数）、虚拟车机照实测开着心跳和时限，
/// 网络用故障注入层的「等下一次重传才接上」（`OutageRecovery.atNextRetransmission`）。时间走虚拟时钟，每步
/// 50 毫秒。断网从哪一刻开始、车机在断网后多久发的轮询，都由用例定，于是各条连接错过还是赶上哪一次重传是算得出来的；
/// 每一格在恢复网络之前先核对这些前提（各条连接下一次重传在第几秒），前提不成立当场报出来，不会悄悄测成别的局面。
final class HalfRevivedSessionTests: XCTestCase {
    override func setUp() {
        super.setUp()
        QuietPoint.shared.install()
    }

    override func tearDown() {
        QuietPoint.shared.remove()
        super.tearDown()
    }

    /// 手机判活的时限：最后一个包之后这么久没动静就拆会话重连。
    private static let livenessLimit = 6.0
    /// 目标：网络恢复之后这么久以内重新出画面。
    ///
    /// 视频口「卡住」的门槛原来是 3.3 秒，这个数是 2.5；门槛放到 5 秒之后（测试台上量出来定的，见
    /// `EasyConnLiveness.videoStallAfter`），断 3.3 秒、画面口没活的那两格里，手机到断网后 5.6 秒才动手，
    /// 网络恢复后 3.00 秒出新画面——只比什么都不做（等画面口自己 6.56 秒那一次重传，恢复后 3.26 秒）早一点。
    /// 这是放宽门槛认下的代价：这种「断一下、恰好只有画面口错过重传」的局面里几乎不再占便宜。
    private static let recoveryBudget = 3.1

    private static let stepNanos: Int64 = 50_000_000

    private final class Rig: @unchecked Sendable {
        let clock = VirtualClock()
        let faults: FaultInjectingFabric
        let car: VirtualEasyConnCar
        let source = ScriptedSource()
        let sink = EasyConnReverseSink()
        let notes = RecordingNotes()
        let controller: CastController

        init() {
            let wire = InMemoryFabric(clock: clock)
            faults = FaultInjectingFabric(wire, clock: clock, seed: 1)
            // 屏参用一台宽屏车机的；一直拉帧；时限、收尾、两种心跳都按实测值开。和真接收端一样认
            // `mirrorRequestReconnect`：画面的口被手机关了不拆会话，0.66 秒后自己把两条口连回来。
            car = VirtualEasyConnCar(
                width: 1908, height: 672, pullCount: 1_000_000, enforceFirstFrameCheck: true,
                videoSilenceTimeout: VirtualEasyConnCar.measuredVideoSilenceTimeout,
                disconnectSettleTime: VirtualEasyConnCar.measuredDisconnectSettleTime,
                heartbeatInterval: VirtualEasyConnCar.measuredHeartbeatInterval,
                controlHeartbeatInterval: VirtualEasyConnCar.measuredControlHeartbeatInterval,
                mirrorRebuildDelay: VirtualEasyConnCar.measuredMirrorRebuildDelay)
            car.start(env: RuntimeEnv(clock: clock, random: DeterministicRandom(seed: 2), fabric: wire))
            let runtime = RuntimeEnv(
                clock: clock, random: DeterministicRandom(seed: 1), fabric: faults, notes: notes)
            let source = self.source
            controller = CastController(
                CastEnvironment(
                    runtime: runtime, sinks: [sink],
                    sources: [SourceOption(id: SourceID("scripted")) { source }],
                    store: InMemoryKeyValueStore()))
        }

        var nowSeconds: Double { Double(clock.now().nanos) / 1e9 }

        /// 发起投屏，等到两头都就位、钟还一步没走：手机在出画面，车机那头握手之后的事也都做完了——
        /// 两种心跳的闹钟挂上了、第一个拉帧请求发出去了。之后各种节拍都从第 0 秒算起。
        /// （只等手机这头「正在出画面」不够：限核加压连跑里撞到过，车机还没挂上控制口的心跳钟就先走了一步，
        /// 它的心跳于是落在 1.05 秒而不是整秒上，后面按整秒等应答的那一步永远等不到。）
        func start() async throws {
            try await controller.cast(toHost: "car", port: 10930, via: sink.id)
            let clock = self.clock
            try await waitUntil("手机在出画面，车机的心跳和拉帧都已就位") {
                guard await self.isStreaming() else { return false }
                // 车机自己的三个定时器都在：控制口心跳、业务口心跳、发出拉帧请求时挂的静默计时。
                let delays = clock.fixturePendingDelays
                return delays.contains(VirtualEasyConnCar.measuredControlHeartbeatInterval)
                    && delays.contains(VirtualEasyConnCar.measuredHeartbeatInterval)
                    && delays.contains(VirtualEasyConnCar.measuredVideoSilenceTimeout)
            }
            XCTAssertEqual(clock.now(), Instant(nanos: 0), "前提——握手期间钟没走")
        }

        func isStreaming() async -> Bool {
            if case .streaming? = await controller.snapshot.session?.phase { return true }
            return false
        }

        /// 车机按次序收到的画面帧号（读不出来的记成 -1）与是否关键帧。
        func pictures() async -> [(sequence: Int, keyframe: Bool)] {
            await car.recorder.frames.compactMap { frame -> (sequence: Int, keyframe: Bool)? in
                guard case .video(let video) = frame else { return nil }
                guard let read = ScriptedFrames.read(video.annexB) else { return (-1, false) }
                return (read.sequence, read.keyframe)
            }
        }

        /// 这次会话里手机这头连到某个端口的那条连接（同一个端口上第 `ordinal` 条）。
        func link(_ port: Int, _ ordinal: Int = 0) -> FaultyLink? {
            faults.links().first { $0.id.endpoint == "phone:\(port)" && $0.id.ordinal == ordinal }
        }

        /// 各方此刻的进度摘成几个数：连续几次读到的都一样，就当这一步的事都做完了。只在数不了任务片段的时候
        /// 用（`QuietPoint` 没装上，比如不在 Linux 上）。
        private func fingerprint() async -> [Int] {
            let links = faults.summary()
            return [
                links.count, links.reduce(0) { $0 + $1.sends }, links.reduce(0) { $0 + $1.receives },
                links.reduce(0) { $0 + $1.bytesSent + $1.bytesReceived }, clock.pendingCount,
                clock.fixturePendingCount, await car.mirror.invitesAnswered, await car.recorder.videoCount(),
                await car.mirror.controlHeartbeatsAnswered, await car.mirror.heartbeatsAnswered,
            ]
        }

        private func settle() async {
            if await QuietPoint.shared.reached() { return }
            var last = await fingerprint()
            var unchanged = 0
            for _ in 0..<400 {
                try? await Task.sleep(nanoseconds: 500_000)
                let current = await fingerprint()
                if current == last {
                    unchanged += 1
                    if unchanged >= 3 { return }
                } else {
                    unchanged = 0
                    last = current
                }
            }
        }

        /// 虚拟时间走一步：拨钟；在出画面的话出一帧；等各方做完。
        func step() async {
            clock.advance(by: TimeSpan(nanos: HalfRevivedSessionTests.stepNanos))
            if await isStreaming() { source.emitVideo() }
            await settle()
        }

        /// 走到虚拟时间的第 `seconds` 秒。
        func run(until seconds: Double) async {
            while nowSeconds < seconds - 1e-6 { await step() }
        }

        /// 网络好着、画面在走的时候往前走到第 `seconds` 秒：每一步都等车机确实收到了这一步出的那一帧、
        /// 整秒上的心跳确实被应答了，再走下一步。（光等「各方不再动」在机器很忙时会等早了：
        /// 限核加压连跑里撞到过，钟走到 1.55 秒，车机一帧都还没收到。）
        func runWhileStreaming(until seconds: Double) async throws {
            let (car, source) = (self.car, self.source)
            while nowSeconds < seconds - 1e-6 {
                let framesBefore = await car.recorder.videoCount()
                clock.advance(by: TimeSpan(nanos: HalfRevivedSessionTests.stepNanos))
                guard source.emitVideo() != nil else { throw WaitTimeout(description: "内容源没在出帧") }
                let beats = Int(nowSeconds + 1e-6)
                try await waitUntil("第 \(String(format: "%.2f", nowSeconds)) 秒：车机收到这一帧、心跳都被应答") {
                    let (frames, answered) = (
                        await car.recorder.videoCount(), await car.mirror.controlHeartbeatsAnswered
                    )
                    return frames > framesBefore && answered >= beats
                }
                await settle()
            }
        }
    }

    /// 断网期间车机在业务口上发不发轮询（真车每两秒发一次，和心跳不同步）。
    private enum BusinessTraffic {
        /// 断网后这么久发一条轮询：业务口上在途的数据从这时算起。
        case pollAfter(Double)
        /// 不另发：业务口上在途的只有下一次心跳。
        case heartbeatOnly
    }

    private struct Measurement {
        /// 网络恢复之前手机的判活就到点了：它已经拆了会话、在重连。这时没有「只活过来一部分」这回事。
        var tornDownBeforeRestore = false
        /// 网络恢复之后多久手机离开「正在出画面」（自己发现，或者被车机断开）；一直没离开为 nil。
        var noticedAfterRestore: Double?
        /// 网络恢复之后多久车机收到断网之后才出的画面。
        var pictureAfterRestore: Double?
        /// 旧会话是谁先放手的：true 是车机（它等到自己的时限、把会话拆了），false 是手机。
        var carGaveUpFirst: Bool?
        var reconnected = false
        var lines: [String] = []
    }

    /// 下一次重传离断网开始多少秒（没有数据在途为 nil）。
    private static func nextRetransmission(
        _ link: FaultyLink?, _ direction: FaultyLink.Direction, cutAt: Double, now: Instant
    ) -> Double? {
        guard let sent = link?.oldestUndelivered(direction) else { return nil }
        let next = RetransmissionSchedule().nextRetransmission(of: sent, notBefore: now)
        return Double(next.nanos) / 1e9 - cutAt
    }

    /// 摆一格并量。
    ///
    /// - Parameters:
    ///   - cutAt: 断网从虚拟时间的第几秒开始。车机的控制口心跳在整秒上，业务口心跳在 3 的倍数秒上，
    ///     所以它定了这两条连接上在途的数据是断网后多久发的。
    ///   - outage: 断多久。
    ///   - business: 断网期间车机在业务口上另发不发轮询。
    ///   - expect: 恢复网络那一刻各条连接上在途的数据下一次重传在断网后第几秒（nil = 没有数据在途，网络一通就是通的）。
    ///     这就是这一格的局面；和算出来的对不上当场报错。手机在网络恢复之前就拆了会话的那几格不核对（传 nil）。
    private func measure(
        _ what: String, cutAt: Double, outage: Double, business: BusinessTraffic,
        expect: (video: Double?, control: Double?, business: Double?)?
    ) async throws -> Measurement {
        let rig = Rig()
        try await rig.start()
        try await rig.runWhileStreaming(until: cutAt)
        let before = await rig.pictures()
        XCTAssertGreaterThanOrEqual(before.count, 15, "\(what)：前提——断网之前画面在走")
        let lastSequenceBefore = before.map(\.sequence).max() ?? -1
        let beats = await rig.car.mirror.controlHeartbeatsAnswered
        XCTAssertEqual(beats, Int(cutAt), "\(what)：前提——控制口的心跳在整秒上，断网前每一个都被应答了")
        let (video, control, c2p) = (rig.link(10710), rig.link(10711), rig.link(10922, 0))
        XCTAssertNotNil(video)
        XCTAssertNotNil(control)
        XCTAssertNotNil(c2p)
        // 这次会话的四条连接（车机连进来的那几条；手机拨出去发邀请的那条不算，它本来就是车机答完就关）。
        let sessionLinks = rig.faults.links().filter { $0.id.role == .accepted }
        XCTAssertEqual(sessionLinks.count, 4, "\(what)：前提——业务口两条、控制口、画面口")

        // 断网：连接都还在，只是不通。
        rig.faults.beginOutage()
        var result = Measurement()
        var polled = false
        while rig.nowSeconds - cutAt < outage - 1e-6 {
            if case .pollAfter(let delay) = business, !polled, rig.nowSeconds - cutAt >= delay - 1e-6 {
                polled = true
                let car = rig.car
                // 车机查手机联网能力的那条轮询。等不到应答它就一直挂着，所以放在后台。
                Task { await car.sendC2P(0x10750) }
                try await waitUntil("\(what)：轮询到了手机这头的网络层") { c2p?.oldestUndelivered(.inbound) != nil }
            }
            await rig.step()
        }
        result.tornDownBeforeRestore = !(await rig.isStreaming())
        if result.tornDownBeforeRestore {
            // 手机已经拆了会话：这几条连接它都关了，谈不上谁活过来。
            result.noticedAfterRestore = 0
            result.carGaveUpFirst = false
            result.lines.append(
                "断 \(String(format: "%.2f", outage)) 秒；网络恢复之前手机的判活已经到点，会话拆了、正在重连")
            XCTAssertNil(expect, "\(what)：前提——网络恢复时手机应当还在出画面，实际它已经拆了会话")
        } else {
            // 恢复之前核对各条连接的局面：在途的数据下一次重传在什么时候。
            let now = rig.clock.now()
            let next = (
                video: Self.nextRetransmission(video, .outbound, cutAt: cutAt, now: now)
                    ?? Self.nextRetransmission(video, .inbound, cutAt: cutAt, now: now),
                control: Self.nextRetransmission(control, .inbound, cutAt: cutAt, now: now),
                business: Self.nextRetransmission(c2p, .inbound, cutAt: cutAt, now: now)
            )
            func shown(_ time: Double?) -> String { time.map { String(format: "%.2f 秒", $0) } ?? "没有数据在途" }
            func matches(_ time: Double?, _ expected: Double?) -> Bool {
                switch (time, expected) {
                case (nil, nil): return true
                case (let time?, let expected?): return abs(time - expected) < 0.011
                default: return false
                }
            }
            result.lines.append(
                "断 \(String(format: "%.2f", outage)) 秒；下一次重传（从断网算起）：画面口 \(shown(next.video))，"
                    + "控制口 \(shown(next.control))，业务口 \(shown(next.business))")
            let expect = try XCTUnwrap(
                expect, "\(what)：前提——网络恢复之前手机应当已经拆了会话，实际它还在出画面；\(result.lines[0])")
            XCTAssertTrue(
                matches(next.video, expect.video),
                "\(what)：前提——画面口该是 \(shown(expect.video))；\(result.lines[0])")
            XCTAssertTrue(
                matches(next.control, expect.control),
                "\(what)：前提——控制口该是 \(shown(expect.control))；\(result.lines[0])")
            XCTAssertTrue(
                matches(next.business, expect.business),
                "\(what)：前提——业务口该是 \(shown(expect.business))；\(result.lines[0])")
        }

        await rig.faults.endOutage(pendingConnects: .goThrough, recovery: .atNextRetransmission())
        let restoredAt = rig.nowSeconds
        while rig.nowSeconds - restoredAt < 20, result.pictureAfterRestore == nil {
            await rig.step()
            if result.noticedAfterRestore == nil, !(await rig.isStreaming()) {
                result.noticedAfterRestore = rig.nowSeconds - restoredAt
                // 谁先放手的：旧会话的连接里有一条是「读到对端结束」，就是车机先关的；手机先关的话，
                // 每一条的结局都是「本端关的」（或者作废）。
                result.carGaveUpFirst = sessionLinks.contains { $0.summary.fate == .peerEnded }
            }
            let pictures = await rig.pictures()
            // 断网之后才出的画面。手机拆过会话的话只认关键帧（旧会话攒着的那几帧不算恢复）。
            let brokeUp = result.noticedAfterRestore != nil
            if pictures.dropFirst(before.count).contains(where: {
                $0.sequence > lastSequenceBefore && ($0.keyframe || !brokeUp)
            }) {
                result.pictureAfterRestore = rig.nowSeconds - restoredAt
            }
        }
        result.reconnected = result.noticedAfterRestore != nil

        // 再走一秒，核对收尾前的状态。
        await rig.run(until: rig.nowSeconds + 1)
        let snapshot = await rig.controller.snapshot
        XCTAssertNil(snapshot.lastEnding, "\(what)：投屏不该因此结束")
        let streaming = await rig.isStreaming()
        XCTAssertTrue(streaming, "\(what)：最后应当在出画面，实际是 \(String(describing: snapshot.session?.phase))")
        XCTAssertNotNil(result.pictureAfterRestore, "\(what)：恢复之后 20 秒内应当重新出画面")
        let rejected = await rig.car.mirror.rejectedFrames
        XCTAssertEqual(rejected, 0, "\(what)：没有帧被车机的首帧检查丢掉")
        let recorded = await rig.car.recorder.frames.compactMap { frame -> Data? in
            guard case .video(let video) = frame else { return nil }
            return video.annexB
        }
        // 连接没断：旧会话攒着的几帧接在断网前的画面后面照样到；重连过的话新会话再从关键帧开始。每一帧都得接得上。
        var whole = ReceivedFrames()
        for frame in recorded { whole.accept(frame) }
        XCTAssertTrue(whole.firstIsKeyframe && whole.isClean, "\(what)：车机收到的全部画面 \(whole.summary)")

        let noticed: String
        if result.tornDownBeforeRestore {
            noticed = "网络恢复后 "
        } else if let after = result.noticedAfterRestore {
            noticed =
                "网络恢复后 \(String(format: "%.2f 秒", after))手机离开「正在出画面」"
                + (result.carGaveUpFirst == true ? "（是车机先把会话拆了）" : "（手机自己发现的）") + "，"
        } else {
            noticed = "手机一直在「正在出画面」、没有重连，网络恢复后 "
        }
        result.lines.append(noticed + "\(Self.seconds(result.pictureAfterRestore))出新画面")

        await rig.controller.stopCasting()
        for link in rig.faults.links() { await link.releasePeer() }
        let census = await rig.faults.settledCensus()
        XCTAssertTrue(
            census.isQuiet, "\(what)：收尾后还剩 \(census)；\(rig.faults.leftovers().joined(separator: "；"))")
        return result
    }

    private static func seconds(_ value: Double?) -> String {
        value.map { String(format: "%.2f 秒", $0) } ?? "一直没有"
    }

    /// 「只活过来一部分」的一格：网络恢复后 `recoveryBudget` 秒内出新画面；会话拆过的话得是手机自己发现的。
    private func assertHalfRevival(_ result: Measurement, _ what: String) throws {
        let live = try XCTUnwrap(result.pictureAfterRestore)
        XCTAssertLessThan(live, Self.recoveryBudget, "\(what)：网络恢复后应当很快出新画面；\(result.lines)")
        if result.reconnected {
            XCTAssertEqual(result.carGaveUpFirst, false, "\(what)：应当是手机自己发现画面口没活，不是等车机拆会话")
        }
    }

    /// 一条连接都没赶在判活到点之前活过来的一格：手机在最后一个包之后满 6 秒自己拆会话、重连，很快出新画面。
    /// 没有哪条通道能证明「网络已经通了」，这一格快不了，但也不许更慢。
    private func assertGivenUpAtTheLivenessLimit(_ result: Measurement, outage: Double, _ what: String) throws
    {
        let live = try XCTUnwrap(result.pictureAfterRestore)
        let noticed = try XCTUnwrap(result.noticedAfterRestore, "\(what)：手机应当自己发现；\(result.lines)")
        let limit = Self.livenessLimit - outage
        // 断网前最后一个包在断网前 50 毫秒以内；每步 50 毫秒。
        XCTAssertGreaterThan(noticed, limit - 0.101, "\(what)：不该早于判活时限；\(result.lines)")
        XCTAssertLessThan(noticed, limit + 0.101, "\(what)：判活满 6 秒准点到；\(result.lines)")
        XCTAssertEqual(result.carGaveUpFirst, false, "\(what)：是手机先拆的会话；\(result.lines)")
        XCTAssertLessThan(live, limit + 1.5, "\(what)：判活到点后一秒半以内出新画面；\(result.lines)")
    }

    // MARK: 器材自己的前提

    /// 车机在控制口上的心跳是一问一答：没等到应答不发下一个（所以断网期间在途的只有一个），等到之后歇一秒再发。
    /// 下面各格算「控制口在途的数据是什么时候发的」靠的就是这个。
    func testTheCarSendsOneControlHeartbeatAtATimeAndWaitsForTheReply() async throws {
        let rig = Rig()
        try await rig.start()
        try await rig.runWhileStreaming(until: 2.5)
        let control = try XCTUnwrap(rig.link(10711))
        var answered = await rig.car.mirror.controlHeartbeatsAnswered
        XCTAssertEqual(answered, 2, "握手之后每秒一个（第 1、2 秒），都被应答了")
        let receivedBefore = control.summary.receives

        rig.faults.beginOutage()
        await rig.run(until: 8.0)
        XCTAssertEqual(
            control.summary.receives, receivedBefore + 1, "断网的 5.5 秒里车机只发了一个心跳：没等到应答，不发下一个")
        XCTAssertEqual(control.oldestUndelivered(.inbound), Instant(nanos: 3_000_000_000), "它是第 3 秒发的")
        answered = await rig.car.mirror.controlHeartbeatsAnswered
        XCTAssertEqual(answered, 2)

        await rig.faults.endOutage()
        await rig.run(until: 8.5)
        answered = await rig.car.mirror.controlHeartbeatsAnswered
        XCTAssertEqual(answered, 3, "网络一通，等着的那个被应答了")
        await rig.run(until: 9.6)
        answered = await rig.car.mirror.controlHeartbeatsAnswered
        XCTAssertEqual(answered, 4, "应答之后歇一秒，再发下一个")
        XCTAssertEqual(rig.clock.pendingDelays.count, rig.clock.pendingCount)
        XCTAssertGreaterThanOrEqual(rig.clock.fixturePendingCount, 1, "车机的心跳闹钟不算被测代码的定时器")

        await rig.controller.stopCasting()
        for link in rig.faults.links() { await link.releasePeer() }
        let census = await rig.faults.settledCensus()
        XCTAssertTrue(census.isQuiet, "收尾后还剩 \(census)；\(rig.faults.leftovers().joined(separator: "；"))")
    }

    // MARK: 断 3 秒：都赶上了发出后 3.15 秒的那一次重传

    /// 对照：断 3 秒，各条连接都赶上了第四次重传（画面口 3.20 秒、控制口 3.60 秒、业务口 3.25 秒）：
    /// 不用重连，恢复后半秒多画面接着走。不能因为新规则把这种本来好好的情形也拆了重连。
    func testAfterAThreeSecondOutageEverythingRevivesWithoutReconnecting() async throws {
        let result = try await measure(
            "断 3 秒，都赶上了", cutAt: 1.55, outage: 3.0, business: .pollAfter(0.1),
            expect: (video: 3.20, control: 3.60, business: 3.25))
        print("断网 3 秒，三条连接都活过来：\n  " + result.lines.joined(separator: "\n  "))
        let live = try XCTUnwrap(result.pictureAfterRestore)
        XCTAssertLessThan(live, 1.0, "各条连接都在恢复后一秒内接上：画面接着走；\(result.lines)")
        XCTAssertFalse(result.reconnected, "都活了：不该重连；\(result.lines)")
    }

    /// 断 3 秒，这回断在车机刚收到一个心跳应答之后（第 3.05 秒）。画面口上断网那一刻在发的那一帧 3.20 秒那一次
    /// 重传赶上了，网络一回来画面就接着走；控制口上丢的是**下一个**心跳——车机每秒一个，它是断网后 0.95 秒才
    /// 发的，3.15 秒那一次重传要到断网后 4.10 秒。这一秒里控制口已经静默了三四秒、视频口又有新数据：不能就此
    /// 断定控制口卡住、把两条口关掉重建——它自己的那次重传马上就到。画面回来之后一直走，不为控制口再黑一次。
    ///
    /// 改之前（控制口门槛 3.3 秒，把 3.15 秒当成从我们的静默算起，漏了那 1 秒心跳）：控制口静默 3.55 秒时动手
    /// 重建，画面回来 0.35 秒之后又黑 0.75 秒。真手机对测试台有一笔就是这个
    /// 样子（`channel=control silentMillis=4253 witness=video action=rebuild-mirror`）；实车上没有过。
    func testAfterAThreeSecondOutageTheControlPortIsNotRebuiltJustAheadOfItsOwnRetransmission() async throws {
        let what = "断 3 秒，画面口先活"
        let (cutAt, outage) = (3.05, 3.0)
        let rig = Rig()
        try await rig.start()
        try await rig.runWhileStreaming(until: cutAt)
        let (video, control) = (rig.link(10710), rig.link(10711))
        rig.faults.beginOutage()
        while rig.nowSeconds - cutAt < outage - 1e-6 { await rig.step() }
        let streaming = await rig.isStreaming()
        XCTAssertTrue(streaming, "\(what)：前提——网络恢复时手机还在出画面")
        let now = rig.clock.now()
        let next = (
            video: Self.nextRetransmission(video, .outbound, cutAt: cutAt, now: now),
            control: Self.nextRetransmission(control, .inbound, cutAt: cutAt, now: now)
        )
        XCTAssertEqual(try XCTUnwrap(next.video), 3.20, accuracy: 0.011, "\(what)：前提——画面口 3.20 秒重传")
        XCTAssertEqual(
            try XCTUnwrap(next.control), 4.10, accuracy: 0.011, "\(what)：前提——控制口的心跳是断网后 0.95 秒发的")
        let beatsBefore = await rig.car.mirror.controlHeartbeatsAnswered

        await rig.faults.endOutage(pendingConnects: .goThrough, recovery: .atNextRetransmission())
        let restoredAt = rig.nowSeconds
        var arrivals: [Double] = []
        var count = await rig.car.recorder.videoCount()
        while rig.nowSeconds - restoredAt < 4 {
            await rig.step()
            let latest = await rig.car.recorder.videoCount()
            if latest > count { arrivals.append(rig.nowSeconds - restoredAt) }
            count = latest
        }
        let first = try XCTUnwrap(arrivals.first, "\(what)：恢复之后应当出新画面")
        XCTAssertLessThan(first, 0.5, "\(what)：画面口的重传一到画面就接着走")
        let longestGap = zip(arrivals, arrivals.dropFirst()).map { $1 - $0 }.max() ?? 0
        XCTAssertLessThan(
            longestGap, 0.101, "\(what)：画面回来之后一直走，没有再断；到的时刻（恢复后）\(arrivals.prefix(30))")
        XCTAssertEqual(rig.notes.notes(about: "easyconn.mirror.rebuild").count, 0, "\(what)：没有重建画面")
        let verdicts = rig.notes.notes(about: "easyconn.liveness").map { note in
            note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
        }
        XCTAssertEqual(verdicts, [], "\(what)：判活没有动手")
        let beatsAfter = await rig.car.mirror.controlHeartbeatsAnswered
        XCTAssertGreaterThanOrEqual(beatsAfter, beatsBefore + 2, "\(what)：控制口自己活过来了，心跳照常")
        // 控制口安静了 4.15 秒自己回来：记了一笔（哪条口、多久）。几个门槛在真手机、实车上该取多少，看的是它。
        let revived = rig.notes.notes(about: "easyconn.revived").map { note in
            note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
        }
        XCTAssertTrue(revived.contains("channel=control afterMs=4150"), "\(what)：记了 \(revived)")
        // 业务口第二条：断网里（第 4 秒）发的那个心跳，等这条连接自己的重传（发出后 3.15 秒）才有应答。
        XCTAssertTrue(revived.contains("channel=p2c afterMs=3150"), "\(what)：记了 \(revived)")

        await rig.controller.stopCasting()
        // 收场时四条口各一笔总账：车机控制口的心跳 1 秒一个，最长一次安静了 4.15 秒。
        let heard = try XCTUnwrap(rig.notes.notes(about: "easyconn.heard").last, "\(what)：收场记了总账")
        XCTAssertEqual(heard["controlBeatMs"], "1000")
        XCTAssertEqual(heard["controlBeatOf"], "4", "这个节拍是拿 4 对算的：断网前两对、活过来之后两对；隔 4.15 秒的那一对不在里面")
        XCTAssertEqual(heard["controlLongestMs"], "4150")
        XCTAssertEqual(heard["p2cLongestMs"], "3150", "我们的心跳最久等了 3.15 秒才有应答")
        XCTAssertEqual(rig.notes.notes(about: "easyconn.heard").count, 1)
        for link in rig.faults.links() { await link.releasePeer() }
        let census = await rig.faults.settledCensus()
        XCTAssertTrue(
            census.isQuiet, "\(what)：收尾后还剩 \(census)；\(rig.faults.leftovers().joined(separator: "；"))")
    }

    /// 断 3.2 秒（第 6.75 到 9.95 秒），这回要等的是业务口第一条。这条口上车机除了每 3 秒一个心跳，测试台那一版
    /// 另有每 2 秒的轮询：上一个包是第 6 秒的心跳，第 8 秒的那条轮询是断网里发的——丢的头一个包就是它。它的
    /// 重传和别的口是同一套（发出之后 0.21 / 0.63 / 1.47 / 3.15 秒）：头三次还在断网里，3.15 秒那一次在第 11.15
    /// 秒、这条口静默 5.15 秒时才到（测试台上把判活关掉量，这条口「最后一个包到恢复后头一个」28 遍里 15 遍
    /// 在 5.07–5.15 秒，恢复后头一个包正是轮询）。网络一通画面口就活了，控制口随后也活了：不能在这条口静默
    /// 4.75 秒时就此断定它卡住、整条重连——它自己的那次重传 0.4 秒之后就到，而画面、触摸、声音都不走这条口，
    /// 用户眼前什么都没坏。
    ///
    /// 改之前（门槛 4.5 秒，照「丢的是 3 秒时才发的心跳、等它 1.47 秒那一次重传」算的）：这条口静默 4.75 秒时
    /// 整条重连，记下的是 `channel-stalled channel=c2p silentMillis=4750 witness=video`。测试台上（真车机
    /// 应用，整网断 2.8 / 3.2 秒共 32 遍）有两笔就是这个样子（静默 4754、4998 毫秒，见证是视频口），另有
    /// 12 遍这条口在 5.05–5.15 秒自己回来；真手机、实车上没有数。
    func testAfterAThreeSecondOutageTheSessionIsNotTornDownJustAheadOfTheBusinessChannelsOwnRetransmission()
        async throws
    {
        let what = "断 3.2 秒，业务口第一条最后活"
        let (cutAt, outage, pollAt) = (6.75, 3.2, 8.0)
        let rig = Rig()
        try await rig.start()
        try await rig.runWhileStreaming(until: cutAt)
        let business = try XCTUnwrap(rig.link(10922), "\(what)：业务口第一条（那个端口上的头一条连接）")
        rig.faults.beginOutage()
        var polled = false
        while rig.nowSeconds - cutAt < outage - 1e-6 {
            if !polled, rig.nowSeconds >= pollAt - 1e-6 {
                polled = true
                let car = rig.car
                // 车机查手机联网能力的那条轮询。等不到应答它就一直挂着，所以放在后台。
                Task { await car.sendC2P(0x10750) }
                try await waitUntil("\(what)：轮询到了手机这头的网络层") {
                    business.oldestUndelivered(.inbound) != nil
                }
            }
            await rig.step()
        }
        let streaming = await rig.isStreaming()
        XCTAssertTrue(streaming, "\(what)：前提——网络恢复时手机还在出画面")
        let sent = try XCTUnwrap(business.oldestUndelivered(.inbound), "\(what)：前提——有包在途")
        XCTAssertEqual(Double(sent.nanos) / 1e9, pollAt, accuracy: 0.011, "\(what)：前提——丢的头一个是第 8 秒的轮询")
        let due = RetransmissionSchedule().nextRetransmission(of: sent, notBefore: rig.clock.now())
        XCTAssertEqual(
            Double(due.nanos) / 1e9, 11.15, accuracy: 0.011, "\(what)：前提——它 3.15 秒那一次重传在第 11.15 秒")
        let (beatsBefore, connectedBefore) = (
            await rig.car.mirror.heartbeatsAnswered, rig.notes.notes(about: "easyconn.connected").count
        )

        await rig.faults.endOutage(pendingConnects: .goThrough, recovery: .atNextRetransmission())
        let restoredAt = rig.nowSeconds
        var arrivals: [Double] = []
        var count = await rig.car.recorder.videoCount()
        while rig.nowSeconds - restoredAt < 4 {
            await rig.step()
            let latest = await rig.car.recorder.videoCount()
            if latest > count { arrivals.append(rig.nowSeconds - restoredAt) }
            count = latest
        }
        let verdicts = rig.notes.notes(about: "easyconn.liveness").map { note in
            note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
        }
        XCTAssertEqual(verdicts, [], "\(what)：判活没有动手")
        XCTAssertEqual(
            rig.notes.notes(about: "easyconn.connected").count, connectedBefore, "\(what)：没有整条重连")
        XCTAssertEqual(rig.notes.notes(about: "easyconn.mirror.rebuild").count, 0, "\(what)：也没有重建画面")
        let first = try XCTUnwrap(arrivals.first, "\(what)：恢复之后应当出新画面")
        XCTAssertLessThan(first, 0.5, "\(what)：画面口的重传一到画面就接着走")
        let longestGap = zip(arrivals, arrivals.dropFirst()).map { $1 - $0 }.max() ?? 0
        XCTAssertLessThan(
            longestGap, 0.101, "\(what)：画面回来之后一直走，没有再断；到的时刻（恢复后）\(arrivals.prefix(30))")
        let beatsAfter = await rig.car.mirror.heartbeatsAnswered
        XCTAssertGreaterThanOrEqual(beatsAfter, beatsBefore + 2, "\(what)：业务口第一条自己活过来了，心跳照常应答")
        let revived = rig.notes.notes(about: "easyconn.revived").map { note in
            note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
        }
        XCTAssertTrue(revived.contains("channel=c2p afterMs=5150"), "\(what)：记了 \(revived)")

        await rig.controller.stopCasting()
        let heard = try XCTUnwrap(rig.notes.notes(about: "easyconn.heard").last, "\(what)：收场记了总账")
        XCTAssertEqual(heard["c2pLongestMs"], "5150")
        for link in rig.faults.links() { await link.releasePeer() }
        let census = await rig.faults.settledCensus()
        XCTAssertTrue(
            census.isQuiet, "\(what)：收尾后还剩 \(census)；\(rig.faults.leftovers().joined(separator: "；"))")
    }

    // MARK: 断 3.3 秒：第四次重传（发出后 3.15 秒）有的赶上、有的错过——只活过来一部分

    /// 只有控制口活了。画面口上断网那一刻正在发的那一帧（断网后 0.05 秒发的）、业务口上断网 0.1 秒时的轮询，
    /// 第四次重传（3.20、3.25 秒）都刚错过，要等到 6.56、6.61 秒；控制口上的心跳是断网 0.45 秒时发的，
    /// 3.60 秒重传、当场活了，之后每秒的心跳照常收发。判活要是「任何一条通道有数据就算活着」就被它骗过，画面干等到
    /// 6.56 秒自己接上（网络恢复后 3.26 秒）；现在画面口静默过了门槛手机就动手，网络恢复后 3.00 秒出新画面。
    func testOnlyTheControlChannelRevivesAfterAnOutageJustOverThreeSeconds() async throws {
        let result = try await measure(
            "只有控制口活了", cutAt: 1.55, outage: 3.3, business: .pollAfter(0.1),
            expect: (video: 6.56, control: 3.60, business: 6.61))
        print("断网 3.3 秒，只有控制口活过来：\n  " + result.lines.joined(separator: "\n  "))
        try assertHalfRevival(result, "只有控制口活了")
    }

    /// 控制口和业务口都活了，画面口没活：业务口上的轮询是断网 0.2 秒时发的，3.35 秒重传，网络一回来就到。
    func testControlAndBusinessReviveButVideoDoesNotAfterAnOutageJustOverThreeSeconds() async throws {
        let result = try await measure(
            "控制口和业务口活了", cutAt: 1.55, outage: 3.3, business: .pollAfter(0.2),
            expect: (video: 6.56, control: 3.60, business: 3.35))
        print("断网 3.3 秒，控制口和业务口活过来、画面口没有：\n  " + result.lines.joined(separator: "\n  "))
        try assertHalfRevival(result, "控制口和业务口活了")
    }

    // MARK: 一条都没赶在判活到点之前活过来

    /// 三条都没活：断网从第 1.95 秒开始，控制口的心跳（第 2 秒）也是断网后 0.05 秒发的，和画面口一样刚错过
    /// 3.20 秒那一次重传。没有哪条通道让手机误以为连接还好，也没有哪条能告诉它网络已经通了：它等到判活满 6 秒
    /// （网络恢复后 2.7 秒）自己拆会话重连。拿它和上面两格对照：那两格有一条活过来的通道证明网络通了，手机可以早一点
    /// 动手；这一格谁也证明不了，只能等满 6 秒。
    func testNothingRevivesAfterAnOutageJustOverThreeSeconds() async throws {
        let result = try await measure(
            "断 3.3 秒，三条都没活", cutAt: 1.95, outage: 3.3, business: .pollAfter(0.1),
            expect: (video: 6.56, control: 6.56, business: 6.61))
        print("断网 3.3 秒，三条连接都没活过来：\n  " + result.lines.joined(separator: "\n  "))
        try assertGivenUpAtTheLivenessLimit(result, outage: 3.3, "断 3.3 秒，三条都没活")
    }

    /// 断 5 秒：三条连接的下一次重传都在 6.5 秒之后，判活先到（第 6 秒，网络恢复后 1 秒）。
    /// 这是判活改成准点之后的取舍：这一段一律在第 6 秒重连，不等它们自己活。
    func testAfterAFiveSecondOutageThePhoneReconnectsAtTheLivenessLimitBeforeAnythingRevives() async throws {
        let result = try await measure(
            "断 5 秒", cutAt: 1.55, outage: 5.0, business: .pollAfter(0.1),
            expect: (video: 6.56, control: 6.96, business: 6.61))
        print("断网 5 秒，判活先到：\n  " + result.lines.joined(separator: "\n  "))
        try assertGivenUpAtTheLivenessLimit(result, outage: 5.0, "断 5 秒")
    }

    // MARK: 断得比判活时限久：网络回来之前手机已经在重连

    /// 断 6.8 秒、7.1 秒：手机第 6 秒就拆了会话，旧连接它都关了，谈不上谁活过来。它关连接的通知也得等重传
    /// 才到车机（控制口上的那一个第 7.47 秒到）：车机在那之前还守着旧会话，不答新邀请。网络恢复后应当很快出新画面。
    func testAfterAnOutageLongerThanTheLivenessLimitThePhoneIsAlreadyReconnecting() async throws {
        for (outage, business) in [
            (6.8, BusinessTraffic.pollAfter(0.1)), (6.8, .heartbeatOnly), (7.1, .pollAfter(0.1)),
        ] {
            let what = "断 \(outage) 秒"
            let result = try await measure(what, cutAt: 1.55, outage: outage, business: business, expect: nil)
            print("断网 \(outage) 秒，手机在网络回来之前已经拆了会话：\n  " + result.lines.joined(separator: "\n  "))
            let live = try XCTUnwrap(result.pictureAfterRestore)
            XCTAssertTrue(result.tornDownBeforeRestore, "\(what)：判活满 6 秒准点到；\(result.lines)")
            XCTAssertLessThan(live, Self.recoveryBudget, "\(what)：网络恢复后应当很快出新画面；\(result.lines)")
        }
    }
}
