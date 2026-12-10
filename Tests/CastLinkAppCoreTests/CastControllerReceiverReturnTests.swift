import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CastLinkAppCore

/// 用例拨的闸：关着的时候等在它上面的都停着，开了就放行。
private final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var closed = false
    private var parked: [CheckedContinuation<Void, Never>] = []

    func close() { lock.withLock { closed = true } }

    func open() {
        let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            closed = false
            defer { parked = [] }
            return parked
        }
        waiting.forEach { $0.resume() }
    }

    /// 有几位正等在闸上。
    var waiting: Int { lock.withLock { parked.count } }

    func pass() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let proceed = lock.withLock { () -> Bool in
                guard closed else { return true }
                parked.append(continuation)
                return false
            }
            if proceed { continuation.resume() }
        }
    }
}

/// 包着一个内容源：停它的时候要先过闸（真的车载界面收尾要挂断手机、关几个口，要一会儿）。别的原样转。
private final class SlowToStop: ProjectionSource, @unchecked Sendable {
    private let inner: any ProjectionSource
    private let gate: Gate

    init(inner: any ProjectionSource, gate: Gate) {
        self.inner = inner
        self.gate = gate
    }

    var id: SourceID { inner.id }
    var capabilities: SourceCapabilities { inner.capabilities }

    func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
        try await inner.start(prefer: prefer, env: env)
    }

    func inject(_ event: InputEvent) async { await inner.inject(event) }
    func reformat(to format: NegotiatedFormat) async -> Bool { await inner.reformat(to: format) }

    func stop() async {
        await gate.pass()
        await inner.stop()
    }
}

/// 用例自己拨的墙上的钟（App 被挂起、手机睡着的那一段，程序的钟不走，只有它在走）。
///
/// 还能在控制器下一次来读它的那一下插一脚（`whenNextRead`）：控制器回到前台、正要定「等过了期限」的那一步
/// 里会来读，用例借这一下在那一步当中做点事。
private final class WallClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_800_000_000)
    private var hook: (@Sendable () -> Void)?
    private var hooksRun = 0

    var now: Date {
        let hook = lock.withLock { () -> (@Sendable () -> Void)? in
            defer { self.hook = nil }
            if self.hook != nil { hooksRun += 1 }
            return self.hook
        }
        hook?()
        return lock.withLock { current }
    }
    func advance(minutes: Double) { lock.withLock { current += minutes * 60 } }
    func whenNextRead(_ hook: @escaping @Sendable () -> Void) { lock.withLock { self.hook = hook } }
    /// 钩子跑过几回（用例拿它确认那一脚真的插进去了）。
    var timesTheHookRan: Int { lock.withLock { hooksRun } }
}

/// 包着虚拟钟、记下每一只挂上的闹钟到点要做的事：用例可以让一只**已经被撤掉**的闹钟再响一下。真的钟上
/// 这就是「撤的那一刻它正好已经响了」——撤不回一个已经在别的线程上跑起来的回调，它那一声晚一步才到。
private final class ClockWhoseAlarmsCanGoOffLate: TimeSource, @unchecked Sendable {
    private let inner: VirtualClock
    private let lock = NSLock()
    private var alarms: [(after: TimeSpan, work: @Sendable () -> Void)] = []

    init(_ inner: VirtualClock) { self.inner = inner }

    func now() -> Instant { inner.now() }

    func schedule(after: TimeSpan, _ work: @escaping @Sendable () -> Void) -> CancelToken {
        lock.withLock { alarms.append((after, work)) }
        return inner.schedule(after: after, work)
    }

    /// 到现在挂过几只时长是 `after` 的闹钟。
    func count(after: TimeSpan) -> Int { lock.withLock { alarms.filter { $0.after == after }.count } }

    /// 时长是 `after` 的闹钟里按挂上的先后第 `index` 只再响一下，不管它撤没撤。
    func goOffLate(after: TimeSpan, index: Int) {
        let work = lock.withLock { alarms.filter { $0.after == after }[index].work }
        work()
    }
}

/// 记下保活被叫了哪几样。
private final class RecordingKeepAlive: CastKeepAlive, @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []

    var calls: [String] { lock.withLock { entries } }
    func castWillStart() async { lock.withLock { entries.append("willStart") } }
    func castDidEnd() async { lock.withLock { entries.append("didEnd") } }
    func appDidEnterBackgroundWhileCasting() async -> Bool { true }
    func appWillEnterForegroundWhileCasting() async {}
}

/// 投着的时候和接收端的连接断了，等它回来有期限（实车上出过：用户下车没点
/// 停止，App 一直停在「等待网络恢复」）：最多等 `CastController.receiverReturnLimit`，还连不回来就把这一次
/// 投屏正常收了——内容源停、保活停，记成「接收端没有再连回来」，不算失败。
final class CastControllerReceiverReturnTests: XCTestCase {
    private struct Rig: Sendable {
        let link = VirtualConnectivityMonitor(initial: .up)
        let world: World
        let sink: HeldSink
        let keepAlive = RecordingKeepAlive()
        let wall = WallClock()
        /// 控制器用的那只钟（包着 `world.clock`）：它挂过的闹钟用例可以让它晚响一下。
        let alarms: ClockWhoseAlarmsCanGoOffLate
        let controller: CastController

        /// - Parameters:
        ///   - stopGate: 给了它，内容源停的时候要先过这道闸。
        ///   - picturesLater: 内容源声明「启动之后画面才来」（车载界面的源是这样）：出第一幅之前是「等第一帧」。
        init(
            reconnect: ReconnectPolicy = ReconnectPolicy(), stopGate: Gate? = nil,
            picturesLater: Bool = false, sink: HeldSink = HeldSink()
        ) {
            self.sink = sink
            world = World(picturesLater: picturesLater, connectivity: link)
            alarms = ClockWhoseAlarmsCanGoOffLate(world.clock)
            var sources = world.sources
            if let stopGate {
                let captures = world.captures
                sources = [
                    SourceOption(id: TestScreenSource.sourceID) {
                        SlowToStop(inner: captures.makeSource(), gate: stopGate)
                    }
                ]
            }
            // 控制器自己的闹钟走包着的那只钟；别的（假链路、编码器、接收端）照旧直接用 `world.clock`，是同一只。
            let runtime = RuntimeEnv(
                clock: alarms, random: world.runtime.random, fabric: world.runtime.fabric,
                connectivity: world.runtime.connectivity, serviceBrowser: world.runtime.serviceBrowser,
                videoEncoders: world.runtime.videoEncoders, notes: world.runtime.notes)
            var environment = CastEnvironment(
                runtime: runtime, sinks: [sink], sources: sources, store: world.store,
                reconnect: reconnect, keepAlive: keepAlive)
            let wall = self.wall
            environment.wallClock = { wall.now }
            controller = CastController(environment)
        }

        var clock: VirtualClock { world.clock }

        /// 投起来、出一帧画面——**这一帧真到了接收端那一头**（记录里有了 `cast.picture.first`）。只等「编码循环
        /// 拿到这一帧」和快照里「正在出画面」不够：那两样都早于它，机器一忙，用例接着断网、拨钟，这一帧还没被
        /// 取走会话就没了——「期限只管出过画面的」，这一次到点就不收（挤着跑 1200 遍撞到过 3 遍）。
        func castUntilPicture() async throws {
            await controller.startDiscovery()
            let (controller, world) = (self.controller, self.world)
            try await waitUntil("接收端出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
            let picturesBefore = world.notes.notes(about: "cast.picture.first").count
            await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
            try await waitUntil("内容源起来了") { world.captures.latestSource?.isStarted == true }
            try await world.emitFrame(0)
            try await waitUntil("正在出画面") { isStreaming(await controller.snapshot) }
            try await waitUntil("第一帧画面到了接收端那一头") {
                world.notes.notes(about: "cast.picture.first").count == picturesBefore + 1
            }
        }

        func phase() async -> SessionPhase? { await controller.snapshot.session?.phase }

        /// 手机的网络断了：等到控制器看到这条会话没了、在等网络回来。
        func loseTheLink() async throws {
            link.set(.down)
            let controller = self.controller
            try await waitUntil("在等网络回来") {
                guard case .waitingForLink? = await controller.snapshot.session?.phase else { return false }
                return true
            }
        }

        /// 让出去好多轮：有不该来的东西的话，这会儿它就来了。
        func settle() async {
            for _ in 0..<200 { await Task.yield() }
        }

        func waitUntilEnded() async throws {
            let controller = self.controller
            try await waitUntil("这一次投屏结束了") {
                let snapshot = await controller.snapshot
                return snapshot.session == nil && snapshot.lastEnding != nil
            }
        }

        var ends: [DiagnosticNote] { world.notes.notes(about: "cast.end") }
    }

    /// 网络断了两分钟没回来：差 1 毫秒还在等，满了就收——不是失败，内容源停了、保活停了，记录里写明等了多久。
    func testACastWhoseReceiverStaysAwayForTheLimitIsEndedWithoutBeingAFailure() async throws {
        XCTAssertEqual(CastController.receiverReturnLimit, .seconds(120))
        let rig = Rig()
        try await rig.castUntilPicture()
        let source = try XCTUnwrap(rig.world.captures.latestSource)
        try await rig.loseTheLink()

        rig.clock.advance(by: .milliseconds(119_999))
        await rig.settle()
        var snapshot = await rig.controller.snapshot
        XCTAssertEqual(snapshot.session?.phase, .waitingForLink, "差 1 毫秒满两分钟：还在等")
        XCTAssertNil(snapshot.lastEnding)
        XCTAssertFalse(source.isStopped)

        rig.clock.advance(by: .milliseconds(1))
        try await rig.waitUntilEnded()
        snapshot = await rig.controller.snapshot
        XCTAssertEqual(snapshot.lastEnding?.cause, .receiverDidNotReturn)
        XCTAssertEqual(snapshot.lastEnding?.peer.identity, "HELD-0001")
        XCTAssertNil(snapshot.lastFailure, "不算失败")
        try await waitUntil("内容源停了") { source.isStopped }
        let keepAlive = rig.keepAlive
        try await waitUntil("保活停了") { keepAlive.calls == ["willStart", "didEnd"] }
        XCTAssertEqual(rig.ends.count, 1)
        let ended = try XCTUnwrap(rig.ends.first)
        XCTAssertEqual(
            [ended["n"], ended["cause"], ended["frames"], ended["afterMs"], ended["waitedMs"]],
            ["1", "receiverDidNotReturn", "1", "120000", "120000"])
        XCTAssertNil(ended["reason"], "不是失败：没有失败的那几项")

        // 之后什么都不再发生：没有第二笔结束，也没去连。
        rig.link.set(.up)
        rig.clock.advance(by: .seconds(300))
        await rig.settle()
        XCTAssertEqual(rig.ends.count, 1)
        XCTAssertEqual(rig.sink.connectsBegun, 1, "这一次投屏已经收了：网络回来也不去连")
    }

    /// 期限从连接断掉的那一刻算，不从每一次重连、每一次换状态重新算：会话先掉了（网络还在），重连了一次没连上，
    /// 一分钟后网络也断了——还是从头一次掉线起满两分钟就收。
    func testTheLimitCountsFromTheFirstLossThroughRetriesAndLinkChanges() async throws {
        let rig = Rig()
        try await rig.castUntilPicture()
        let lostAt = rig.clock.now()
        let (controller, sink, clock) = (rig.controller, rig.sink, rig.clock)
        let backoff = ReconnectPolicy().backoff
        let mark = clock.scheduledCount
        rig.sink.failNextConnect(TransportError.refused)
        rig.sink.dropSession()
        try await waitUntil("会话掉了，在重连") {
            guard case .reconnecting? = await controller.snapshot.session?.phase else { return false }
            return true
        }
        // 等重连前的退避挂上了，正好拨过这一次退避：重连一次、被拒了，又在退避。原来是边等边拨、不封顶
        // ——机器一忙，「重连了一次、还在重连」成立的那一会儿没被看见，钟接着走过了第二次退避，第二次重连是
        // 连得上的（只让下一次连接失败），这个条件就再也等不到了（控制器整包快等 160 遍红过 1 遍，失败时钟
        // 已经被拨到 640 秒）。
        let armed = await clock.newTimer(since: mark, lasting: backoff)
        XCTAssertTrue(armed, "重连前的退避挂上了")
        clock.advance(by: backoff)
        try await waitUntil("重连了一次，没连上") {
            guard case .reconnecting(let attempt, _)? = await controller.snapshot.session?.phase else {
                return false
            }
            return sink.connectsBegun == 2 && attempt >= 2
        }
        sink.holdConnects()
        clock.advance(by: TimeSpan(nanos: lostAt.nanos + 60_000_000_000 - clock.now().nanos))
        rig.link.set(.down)
        await rig.settle()

        clock.advance(by: TimeSpan(nanos: lostAt.nanos + 119_999_000_000 - clock.now().nanos))
        await rig.settle()
        var snapshot = await rig.controller.snapshot
        XCTAssertNotNil(snapshot.session, "从头一次掉线起差 1 毫秒满两分钟：还在")
        XCTAssertNil(snapshot.lastEnding)

        clock.advance(by: .milliseconds(1))
        try await rig.waitUntilEnded()
        snapshot = await rig.controller.snapshot
        XCTAssertEqual(snapshot.lastEnding?.cause, .receiverDidNotReturn)
        XCTAssertEqual(rig.ends.first?["afterMs"], "120000")
    }

    /// 期限之内连回来了：期限作废，接着投多久都行；再掉一次重新算两分钟。
    func testComingBackInTimeCallsTheLimitOffAndANewLossStartsANewOne() async throws {
        let rig = Rig()
        try await rig.castUntilPicture()
        try await rig.loseTheLink()
        rig.clock.advance(by: .seconds(100))
        await rig.settle()

        rig.link.set(.up)
        let (controller, sink) = (rig.controller, rig.sink)
        // 网络回来就接着连，不用退避（断的是网，不算一次失败）：第二条会话建好，接着出画面。
        try await waitUntil("连回来了，接着出画面") {
            let streaming = isStreaming(await controller.snapshot)
            return streaming && sink.connects == 2
        }
        rig.clock.advance(by: .seconds(600))
        await rig.settle()
        var snapshot = await rig.controller.snapshot
        XCTAssertTrue(isStreaming(snapshot), "连回来之后过了十分钟：照常投着")
        XCTAssertNil(snapshot.lastEnding)
        XCTAssertEqual(snapshot.session?.reconnects, 1)

        try await rig.loseTheLink()
        rig.clock.advance(by: .milliseconds(119_999))
        await rig.settle()
        snapshot = await rig.controller.snapshot
        XCTAssertNotNil(snapshot.session, "第二次掉线：重新算，差 1 毫秒还在")
        rig.clock.advance(by: .milliseconds(1))
        try await rig.waitUntilEnded()
        snapshot = await rig.controller.snapshot
        XCTAssertEqual(snapshot.lastEnding?.cause, .receiverDidNotReturn)
    }

    /// 等了一阵接收端连回来了（那只闹钟撤了），接着又断了（新挂一只，从头算两分钟）。可头一只闹钟在被撤的
    /// 那一刻其实已经响了，它那一声晚一步才到控制器：这一声不算数——新的这一轮才刚开始等，照旧等满两分钟，
    /// 记的「等了多久」从第二次断开算。只看「现在挂没挂着闹钟」的话，这一声会把刚开始的这一轮当场收掉。
    func testAnAlarmFromAnEarlierWaitThatGoesOffLateDoesNotEndTheNewWait() async throws {
        let rig = Rig()
        try await rig.castUntilPicture()
        let limit = CastController.receiverReturnLimit
        let alarmsBefore = rig.alarms.count(after: limit)
        try await rig.loseTheLink()
        XCTAssertEqual(rig.alarms.count(after: limit), alarmsBefore + 1, "头一只闹钟挂上了")

        rig.link.set(.up)
        let (controller, sink, clock) = (rig.controller, rig.sink, rig.clock)
        try await waitUntil("连回来了，接着出画面") {
            let streaming = isStreaming(await controller.snapshot)
            return streaming && sink.connects == 2
        }
        try await rig.loseTheLink()
        XCTAssertEqual(rig.alarms.count(after: limit), alarmsBefore + 2, "又断了：新挂了一只")
        let lostAgainAt = clock.now()

        rig.alarms.goOffLate(after: limit, index: alarmsBefore)
        await rig.settle()
        guard case .waitingForLink? = await rig.phase() else { return XCTFail("新的这一轮还在等") }
        XCTAssertEqual(rig.ends.count, 0, "头一只闹钟晚到的那一声不算数")

        clock.advance(by: TimeSpan(nanos: lostAgainAt.nanos + limit.nanos - clock.now().nanos))
        try await rig.waitUntilEnded()
        XCTAssertEqual(rig.ends.count, 1)
        let ended = try XCTUnwrap(rig.ends.first)
        XCTAssertEqual(
            [ended["cause"], ended["why"], ended["waitedMs"]], ["receiverDidNotReturn", "limit", "120000"],
            "照旧等满两分钟才收，从第二次断开算")
    }

    /// 等着的时候用户自己点了停止：就是用户停的，之后到了两分钟也不再多出一笔结束。
    func testStoppingWhileWaitingIsTheUsersStop() async throws {
        let rig = Rig()
        try await rig.castUntilPicture()
        try await rig.loseTheLink()
        rig.clock.advance(by: .seconds(30))
        await rig.controller.stopCasting()
        var snapshot = await rig.controller.snapshot
        XCTAssertEqual(snapshot.lastEnding?.cause, .stoppedInApp)

        rig.clock.advance(by: .seconds(300))
        await rig.settle()
        snapshot = await rig.controller.snapshot
        XCTAssertEqual(snapshot.lastEnding?.cause, .stoppedInApp)
        XCTAssertEqual(rig.ends.map { $0["cause"] }, ["stoppedInApp"])
    }

    /// 头一次连上之前不归这个期限管（那有它自己的时限和重试额度）：头一次连接卡了两分多钟，这一次投屏还在连。
    func testTheLimitDoesNotApplyBeforeTheFirstConnection() async throws {
        let rig = Rig()
        rig.sink.holdConnects()
        await rig.controller.startDiscovery()
        let (controller, sink) = (rig.controller, rig.sink)
        try await waitUntil("接收端出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
        await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
        try await waitUntil("去连了（卡着）") { sink.connectsBegun == 1 }

        rig.clock.advance(by: .seconds(121))
        await rig.settle()
        let snapshot = await rig.controller.snapshot
        XCTAssertEqual(snapshot.session?.phase, .connecting)
        XCTAssertNil(snapshot.lastEnding)
        XCTAssertEqual(rig.ends.count, 0)
        // 这一次投屏还活着：这时接收端连上了，照常往下走、出画面（要是两分钟时被收掉了，连上也没有下文）。
        sink.releaseConnects()
        let world = rig.world
        try await waitUntil("连上了，内容源起来了") {
            sink.connects == 1 && world.captures.latestSource?.isStarted == true
        }
        try await world.emitFrame(0)
        try await waitUntil("出画面了") { isStreaming(await controller.snapshot) }
        XCTAssertEqual(rig.ends.count, 0)
        await rig.controller.stopCasting()
    }

    // MARK: 收场之后下次出现要能自动连上

    /// 不撤广播的车机：熄火下车，手机离了网，发现那一头收不到它下线——它一直留在列表里。App 在后台，两分钟
    /// 到点收场（发现也停了）。再上车回到前台：重新开始找，它一出现就自动连上。原来「自动连」要它下线过才
    /// 算数，而它没有下线的那一下，从此不再自动连。
    func testACarThatNeverLeftTheListIsAutoConnectedAfterTheAppComesBack() async throws {
        let rig = Rig()
        try await rig.castUntilPicture()
        await rig.controller.applicationDidEnterBackground()
        try await rig.loseTheLink()
        rig.clock.advance(by: .seconds(120))
        try await rig.waitUntilEnded()
        var snapshot = await rig.controller.snapshot
        XCTAssertEqual(snapshot.lastEnding?.cause, .receiverDidNotReturn)
        XCTAssertEqual(snapshot.receivers.rows.count, 1, "它没下线过：那一行还留在列表里")
        await rig.settle()
        XCTAssertEqual(rig.sink.connectsBegun, 1, "收场的那一刻不对着留下的旧行再投一次")

        // 再上车：网络回来，App 回到前台，重新开始找，车机报上来。
        rig.link.set(.up)
        await rig.controller.applicationWillEnterForeground()
        let (controller, sink) = (rig.controller, rig.sink)
        try await waitUntil("自动连上了") { sink.connects == 2 }
        snapshot = await controller.snapshot
        XCTAssertNotNil(snapshot.session)
        XCTAssertEqual(rig.world.notes.notes(about: "cast.start").map { $0["by"] }, ["user", "auto"])
        await rig.controller.stopCasting()
    }

    /// 出过画面、网络在、车机一直连不上（如车机重启一直未起）：重连持续到两分钟期限收场后，回到前台重新找到它时自动连。
    func testTheSameAfterRetriesRanOut() async throws {
        let once = ReconnectPolicy(maxReconnects: 1, backoff: .milliseconds(100))
        let rig = Rig(reconnect: once)
        try await rig.castUntilPicture()
        await rig.controller.applicationDidEnterBackground()
        rig.sink.failEveryConnect(TransportError.refused)
        let (controller, sink, clock) = (rig.controller, rig.sink, rig.clock)
        let dropped = clock.scheduledCount
        rig.sink.dropSession()
        await clock.passEveryBackoff(of: once, since: dropped)
        await rig.settle()
        let stillTrying = await controller.snapshot.session
        XCTAssertNotNil(stillTrying, "出过画面后连不上不因 maxReconnects 提前收场")
        clock.advance(by: CastController.receiverReturnLimit)
        try await waitUntil("等满两分钟期限，这一次收场了") {
            let snapshot = await controller.snapshot
            return snapshot.session == nil && snapshot.lastEnding != nil
        }
        let ended = await controller.snapshot
        XCTAssertEqual(ended.lastEnding?.cause, .receiverDidNotReturn)
        let begun = sink.connectsBegun

        sink.failEveryConnect(nil)
        await controller.applicationWillEnterForeground()
        try await waitUntil("自动连上了") { sink.connectsBegun == begun + 1 && sink.connects == 2 }
        XCTAssertEqual(rig.world.notes.notes(about: "cast.start").last?["by"], "auto")
        await controller.stopCasting()
    }

    /// 这样记下的「下次重新找时上膛」，用户自己动过手就作废：收场之后他手动投了一次又点了停止，再重新找
    /// 一遍不会被自动连回去（点停止之后十分钟不自动连的规矩照旧）。
    func testAStopByTheUserAfterwardsCallsOffTheRearming() async throws {
        let rig = Rig()
        try await rig.castUntilPicture()
        await rig.controller.applicationDidEnterBackground()
        try await rig.loseTheLink()
        rig.clock.advance(by: .seconds(120))
        try await rig.waitUntilEnded()

        rig.link.set(.up)
        let (controller, sink) = (rig.controller, rig.sink)
        await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
        try await waitUntil("手动投上了") { sink.connects == 2 }
        await controller.stopCasting()
        await controller.startDiscovery()
        try await waitUntil("重新找到了它") { await controller.snapshot.receivers.rows.count == 1 }
        await rig.settle()
        XCTAssertEqual(sink.connectsBegun, 2, "用户停的：不自动连回去")
        let snapshot = await controller.snapshot
        XCTAssertNil(snapshot.session)
    }

    /// 期限只管出过画面的：连上了、一幅画面都还没出（车载界面还在等手机的系统来连）网络就断了——过了两分钟
    /// 也不在这里收，不能把一次根本没成的投屏说成「已自动结束」；它照旧等下去，网络回来接着连、出画面
    /// （或者由内容源自己的时限以失败收掉）。
    func testACastThatNeverShowedAPictureIsNotEndedByTheLimit() async throws {
        let rig = Rig(picturesLater: true)
        await rig.controller.startDiscovery()
        let (controller, sink, world, clock) = (rig.controller, rig.sink, rig.world, rig.clock)
        try await waitUntil("接收端出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
        await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
        try await waitUntil("连上了，内容源起来了，在等第一帧") {
            guard case .starting? = await controller.snapshot.session?.phase else { return false }
            return world.captures.latestSource?.isStarted == true
        }
        try await rig.loseTheLink()

        clock.advance(by: .seconds(121))
        await rig.settle()
        let snapshot = await controller.snapshot
        XCTAssertEqual(snapshot.session?.phase, .waitingForLink, "没出过画面：过了两分钟还在等，不在这里收")
        XCTAssertNil(snapshot.lastEnding)
        XCTAssertEqual(rig.ends.count, 0)

        // 这一次投屏还活着：网络回来接着连，第一幅画面到了就是正在投。
        rig.link.set(.up)
        try await waitUntil("网络回来：重新连上了") { sink.connects == 2 }
        try await world.emitFrame(0)
        try await waitUntil("出画面了") { isStreaming(await controller.snapshot) }
        XCTAssertEqual(rig.ends.count, 0)
        await rig.controller.stopCasting()
    }

    /// 收了之后自动连接的规矩不动：这台接收端下线过、再出现，照旧自动连上；一直挂在列表里没下线过的，
    /// 不因为到了期限就自己再连一次。
    func testAfterwardsTheUsualAutoConnectRulesApply() async throws {
        // 掉线期间它从列表里下线了：再出现时自动连。
        let left = Rig()
        try await left.castUntilPicture()
        try await left.loseTheLink()
        left.sink.goOffline()
        let leftController = left.controller
        try await waitUntil("从列表里下线了") { await leftController.snapshot.receivers.rows.isEmpty }
        left.clock.advance(by: .seconds(120))
        try await left.waitUntilEnded()
        left.link.set(.up)
        left.sink.comeOnline()
        let (leftWorld, leftSink) = (left.world, left.sink)
        try await waitUntil("又出现了：自动连上") {
            leftWorld.notes.notes(about: "cast.start").count == 2 && leftSink.connects == 2
        }
        XCTAssertEqual(left.world.notes.notes(about: "cast.start").last?["by"], "auto")
        await left.controller.stopCasting()

        // 一直在列表里：到了期限收掉之后不自己再连。
        let stayed = Rig()
        try await stayed.castUntilPicture()
        try await stayed.loseTheLink()
        stayed.clock.advance(by: .seconds(120))
        try await stayed.waitUntilEnded()
        stayed.link.set(.up)
        stayed.sink.comeOnline()
        await stayed.settle()
        let snapshot = await stayed.controller.snapshot
        XCTAssertNil(snapshot.session, "没下线过：不自动连")
        XCTAssertEqual(stayed.world.notes.notes(about: "cast.start").count, 1)
        XCTAssertEqual(stayed.sink.connectsBegun, 1)
    }

    /// 到期限收这一次的时候，内容源收尾要一会儿；接收端偏偏在这一会儿里又出现了——那一下连不成（收尾没做完什么
    /// 都开始不了），收完补看一眼，照旧自动连上，不会就此漏掉。
    func testAReceiverThatComesBackWhileTheEndingIsStillBeingTornDownIsStillAutoConnected() async throws {
        let gate = Gate()
        let rig = Rig(stopGate: gate)
        try await rig.castUntilPicture()
        try await rig.loseTheLink()
        rig.sink.goOffline()
        let (controller, sink, world) = (rig.controller, rig.sink, rig.world)
        try await waitUntil("从列表里下线了") { await controller.snapshot.receivers.rows.isEmpty }

        gate.close()
        rig.clock.advance(by: .seconds(120))
        try await rig.waitUntilEnded()
        try await waitUntil("内容源正卡在收尾上") { gate.waiting >= 1 }
        // 收尾还没做完，它又出现了。
        rig.link.set(.up)
        sink.comeOnline()
        try await waitUntil("又在列表里了") { await controller.snapshot.receivers.rows.count == 1 }
        await rig.settle()
        XCTAssertEqual(world.notes.notes(about: "cast.start").count, 1, "收尾没做完：还开始不了")

        gate.open()
        try await waitUntil("收完了：补看一眼，自动连上") {
            world.notes.notes(about: "cast.start").count == 2 && sink.connects == 2
        }
        XCTAssertEqual(world.notes.notes(about: "cast.start").last?["by"], "auto")
        await rig.controller.stopCasting()
    }

    /// 不撤广播的车机，App 偏偏在「到期限收这一次」的收尾还没做完时回到了前台（熄火下车之后 App 被系统挂起的
    /// 话，那只两分钟的闹钟就是在回到前台的那一下才到点的）：发现这时还开着（收尾没做完，没来得及停），可
    /// 欠着一次「重新找时上膛」——当场重新找；车机报上来的那一下收尾没做完，连不成；收完补看一眼，自动连上。
    /// 原来那一笔「欠着」是收尾做完之后才记的：回前台时发现开着、什么都不做，收完之后留下的旧行一直留着，
    /// 人在车上却不自动连。
    func testComingBackToTheAppWhileTheEndingIsStillBeingTornDownStillAutoConnects() async throws {
        let gate = Gate()
        let rig = Rig(stopGate: gate)
        try await rig.castUntilPicture()
        await rig.controller.applicationDidEnterBackground()
        try await rig.loseTheLink()
        let (controller, sink, world) = (rig.controller, rig.sink, rig.world)

        gate.close()
        rig.clock.advance(by: .seconds(120))
        try await rig.waitUntilEnded()
        try await waitUntil("内容源正卡在收尾上") { gate.waiting >= 1 }
        var snapshot = await controller.snapshot
        XCTAssertEqual(snapshot.receivers.rows.count, 1, "它没下线过：那一行还留在列表里")

        // 收尾还没做完：网络回来，App 回到前台——重新开始找（又找了一遍），车机报上来。
        let discoveriesBefore = sink.discoveriesBegun
        rig.link.set(.up)
        await controller.applicationWillEnterForeground()
        XCTAssertEqual(sink.discoveriesBegun, discoveriesBefore + 1, "欠着一次重新找：发现开着也重来")
        try await waitUntil("重新找到了它") { await controller.snapshot.receivers.rows.count == 1 }
        await rig.settle()
        XCTAssertEqual(world.notes.notes(about: "cast.start").count, 1, "收尾没做完：还开始不了")
        XCTAssertEqual(sink.connectsBegun, 1)

        gate.open()
        try await waitUntil("收完了：补看一眼，自动连上") {
            world.notes.notes(about: "cast.start").count == 2 && sink.connects == 2
        }
        snapshot = await controller.snapshot
        XCTAssertNotNil(snapshot.session)
        XCTAssertEqual(world.notes.notes(about: "cast.start").map { $0["by"] }, ["user", "auto"])
        await controller.stopCasting()
    }

    /// 同样是收尾还没做完，可这一会儿里用户点了停止：上的膛作废，收完不自动连，之后重新找一遍也不连。
    func testAStopByTheUserWhileTheEndingIsStillBeingTornDownCallsOffTheRearming() async throws {
        let gate = Gate()
        let rig = Rig(stopGate: gate)
        try await rig.castUntilPicture()
        await rig.controller.applicationDidEnterBackground()
        try await rig.loseTheLink()
        let (controller, sink, world) = (rig.controller, rig.sink, rig.world)

        gate.close()
        rig.clock.advance(by: .seconds(120))
        try await rig.waitUntilEnded()
        try await waitUntil("内容源正卡在收尾上") { gate.waiting >= 1 }
        // 「停止」登记上了再放闸：只「让出几轮」的话，机器一忙它还没轮到跑，收尾先做完了。
        let intentsBefore = await controller.intentsSoFar
        let stopping = Task { await controller.stopCasting() }
        try await waitUntil("停止登记上了") { await controller.intentsSoFar == intentsBefore + 1 }
        gate.open()
        await stopping.value

        rig.link.set(.up)
        await controller.startDiscovery()
        try await waitUntil("重新找到了它") { await controller.snapshot.receivers.rows.count == 1 }
        await rig.settle()
        let snapshot = await controller.snapshot
        XCTAssertNil(snapshot.session, "用户点过停止：不自动连回去")
        XCTAssertEqual(world.notes.notes(about: "cast.start").count, 1)
        XCTAssertEqual(sink.connectsBegun, 1)
    }

    // MARK: 回到前台时早就过了期限

    /// 熄火下车，App 被系统挂起：程序的钟不走、那只两分钟的闹钟不响。过了三分钟再上车、回到前台——按墙上的
    /// 钟早过了期限：这一次当场到此为止（不等那只闹钟），重新找，车机报上来自动连上。不这样的话闹钟在回前台
    /// 之后才响，收场时 App 已在前台，照规矩那一刻不连，人在车上却不自动连。
    func testComingBackAfterTheLimitHasPassedOnTheWallClockEndsTheCastAndAutoConnects() async throws {
        let rig = Rig()
        try await rig.castUntilPicture()
        await rig.controller.applicationDidEnterBackground()
        try await rig.loseTheLink()
        let (controller, sink, world) = (rig.controller, rig.sink, rig.world)

        // 回到前台的那一下网络还没回来（车机的热点还没起来）：当场收，重新找，车机报上来就自动投它；
        // 随后网络回来，连上。
        rig.wall.advance(minutes: 3)
        await controller.applicationWillEnterForeground()
        try await waitUntil("收完，重新找到它，自动投它") { world.notes.notes(about: "cast.start").count == 2 }
        rig.link.set(.up)
        try await waitUntil("网络回来，连上了") { sink.connects == 2 }
        XCTAssertEqual(world.notes.notes(about: "cast.start").map { $0["by"] }, ["user", "auto"])
        let end = try XCTUnwrap(rig.ends.first)
        XCTAssertEqual(
            [end["cause"], end["why"], end["waitedMs"]], ["receiverDidNotReturn", "limit", "180000"])
        XCTAssertEqual(rig.clock.now().nanos, 0, "程序的钟一下没走：不是那只闹钟收的")
        await controller.stopCasting()
    }

    /// 回到前台、按墙上的钟定了「等过了期限，到此为止」的那一步里，这一次投屏正好自己结束了（内容源自己
    /// 收了）：结局是先定下的那一个——「接收端没有再连回来」，只记一笔。
    ///
    /// 定下「到此为止」的那一步要当场把这一次投屏收掉（它不在了、结束那一笔记了），不能把这一半留给另起的
    /// 任务：留着的话，那个任务起来之前这一次投屏还「在」，先排到的「它自己结束了」那一声会照着一次还活着的
    /// 投屏去办，记成「投完了」，把已经定下的结局盖掉。
    ///
    /// 摆法：控制器在那一步里来读墙上的钟的那一下，钩子里让内容源自己结束，并且在那一步里待到「它自己
    /// 结束了」那一声排到了控制器门口（收场的任务问过内容源「是不是断掉的」之后紧接着就来报），再往下走。
    func testAnEndingDecidedOnComingBackLateStandsEvenIfTheCastEndsByItselfInThatInstant() async throws {
        let rig = Rig()
        try await rig.castUntilPicture()
        await rig.controller.applicationDidEnterBackground()
        try await rig.loseTheLink()
        let (controller, world) = (rig.controller, rig.world)
        let capture = try XCTUnwrap(world.captures.latestCapture)
        let source = try XCTUnwrap(world.captures.latestSource)

        rig.wall.advance(minutes: 3)
        rig.wall.whenNextRead {
            capture.finish()
            let deadline = Date().addingTimeInterval(5)
            while source.timesAsked.afterPicture == 0, Date() < deadline { usleep(1000) }
            // 问完紧接着就是来报的那一下：留出它排到控制器门口的工夫。
            usleep(100_000)
        }
        await controller.applicationWillEnterForeground()
        XCTAssertEqual(rig.wall.timesTheHookRan, 1, "前提——内容源是在控制器定「到此为止」的那一步里结束的")
        XCTAssertEqual(source.timesAsked.afterPicture, 1, "前提——这一次投屏自己走到了收场、来报过")

        // 只看这一次投屏是怎么收的。收完之后控制器会重新找、车机报上来就自动再投一次（那是另一次投屏，
        // 别的用例管），所以不等「没在投」，也不拿最后的快照来比。
        let notes = world.notes
        try await waitUntil("这一次投屏收了，记了一笔") { !notes.notes(about: "cast.end").isEmpty }
        let ended = try XCTUnwrap(rig.ends.first)
        XCTAssertEqual(
            [ended["n"], ended["cause"], ended["why"], ended["waitedMs"]],
            ["1", "receiverDidNotReturn", "limit", "180000"], "结局是先定下的那一个")
        await controller.stopCasting()
        XCTAssertEqual(
            rig.ends.filter { $0["n"] == "1" }.map { $0["cause"] }, ["receiverDidNotReturn"],
            "这一次投屏只记一笔：后到的「它自己结束了」不再记成「投完了」")
    }

    /// 墙上的钟没过期限就回来了：什么都不改，接着等；网络回来，还是这一次投屏接着连上。
    func testComingBackBeforeTheLimitChangesNothing() async throws {
        let rig = Rig()
        try await rig.castUntilPicture()
        await rig.controller.applicationDidEnterBackground()
        try await rig.loseTheLink()
        let (controller, sink, world) = (rig.controller, rig.sink, rig.world)

        rig.wall.advance(minutes: 1.9)
        await controller.applicationWillEnterForeground()
        await rig.settle()
        guard case .waitingForLink? = await rig.phase() else { return XCTFail("还在等网络回来") }
        XCTAssertEqual(rig.ends.count, 0)

        rig.link.set(.up)
        try await waitUntil("同一次投屏连回来了") { sink.connects == 2 }
        XCTAssertEqual(world.notes.notes(about: "cast.start").count, 1)
        XCTAssertEqual(rig.ends.count, 0)
        await controller.stopCasting()
    }

    /// 墙上的钟被往回拨了（用户改了时间）：算没过期限，不出事。
    func testAWallClockSetBackwardsCountsAsNotPastTheLimit() async throws {
        let rig = Rig()
        try await rig.castUntilPicture()
        await rig.controller.applicationDidEnterBackground()
        try await rig.loseTheLink()

        rig.wall.advance(minutes: -30)
        await rig.controller.applicationWillEnterForeground()
        await rig.settle()
        guard case .waitingForLink? = await rig.phase() else { return XCTFail("还在等网络回来") }
        XCTAssertEqual(rig.ends.count, 0)
        await rig.controller.stopCasting()
    }

    /// 一幅画面都没出过的不归期限管：回到前台时墙上的钟过了也不收（和那只闹钟一个口径）。
    func testComingBackLateDoesNotEndACastThatNeverShowedAPicture() async throws {
        let rig = Rig(picturesLater: true)
        await rig.controller.startDiscovery()
        let (controller, world) = (rig.controller, rig.world)
        try await waitUntil("接收端出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
        await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
        try await waitUntil("内容源起来了，在等第一帧") { world.captures.latestSource?.isStarted == true }
        await controller.applicationDidEnterBackground()
        try await rig.loseTheLink()

        rig.wall.advance(minutes: 3)
        await controller.applicationWillEnterForeground()
        await rig.settle()
        guard case .waitingForLink? = await rig.phase() else { return XCTFail("还在等网络回来") }
        XCTAssertEqual(rig.ends.count, 0, "没出过画面：不说成「已自动结束」")
        await controller.stopCasting()
    }

    /// 回到前台当场收的那一下，收尾还没做完用户就点了停止：停止算数，收完不自动连。
    func testAStopRightAfterComingBackLateWins() async throws {
        let gate = Gate()
        let rig = Rig(stopGate: gate)
        try await rig.castUntilPicture()
        await rig.controller.applicationDidEnterBackground()
        try await rig.loseTheLink()
        let (controller, sink, world) = (rig.controller, rig.sink, rig.world)

        gate.close()
        rig.wall.advance(minutes: 3)
        await controller.applicationWillEnterForeground()
        try await waitUntil("内容源正卡在收尾上") { gate.waiting >= 1 }
        // 「停止」登记上了再放闸（收尾先做完的话，收完那一下「补看一眼」会先自动连上，再被这一下停止停掉）。
        let intentsBefore = await controller.intentsSoFar
        let stopping = Task { await controller.stopCasting() }
        try await waitUntil("停止登记上了") { await controller.intentsSoFar == intentsBefore + 1 }
        gate.open()
        await stopping.value
        await rig.settle()

        let snapshot = await controller.snapshot
        XCTAssertNil(snapshot.session, "用户点了停止：不自动连")
        XCTAssertEqual(world.notes.notes(about: "cast.start").count, 1)
        XCTAssertEqual(sink.connectsBegun, 1)
    }

    /// 回到前台按墙上的钟收了之后，那只闹钟晚到（程序的钟这才走满两分钟）：不算数，不把刚自动连上的这一次
    /// 又收掉。
    func testTheTimerArrivingAfterTheCastWasEndedOnComingBackDoesNothing() async throws {
        let rig = Rig()
        try await rig.castUntilPicture()
        await rig.controller.applicationDidEnterBackground()
        try await rig.loseTheLink()
        let (controller, sink, world) = (rig.controller, rig.sink, rig.world)

        rig.wall.advance(minutes: 3)
        await controller.applicationWillEnterForeground()
        try await waitUntil("收完，自动投它") { world.notes.notes(about: "cast.start").count == 2 }
        rig.link.set(.up)
        try await waitUntil("网络回来，连上了") { sink.connects == 2 }
        rig.clock.advance(by: .seconds(120))
        await rig.settle()
        let snapshot = await controller.snapshot
        XCTAssertNotNil(snapshot.session, "自动连上的这一次还在")
        XCTAssertEqual(rig.ends.count, 1)
        await controller.stopCasting()
    }

    // MARK: 网络还在，只是连不上

    /// 额度小一点的重连：连着两次连不上就不再试。
    private static let impatient = ReconnectPolicy(maxReconnects: 2, backoff: .milliseconds(100))

    /// 会话掉了、之后每一次都连不上：每一次失败之后的退避挂上了就正好拨过它（`impatient` 的那几只），等到这一次
    /// 投屏结束。
    /// - Parameters:
    ///   - mark: 让会话掉线的那一步之前钟上的记号。
    ///   - backoffs: 一共要拨过几只退避。连不上的是额度那么多只；头一次重连就被明确拒绝的不再试，只有一只。
    private func waitUntilGivenUp(
        _ rig: Rig, since mark: Int, backoffs: Int = impatient.maxReconnects, file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let (controller, clock) = (rig.controller, rig.clock)
        var policy = Self.impatient
        policy.maxReconnects = backoffs
        await clock.passEveryBackoff(of: policy, since: mark, file: file, line: line)
        try await waitUntil("重连的额度用完，这一次投屏结束了", file: file, line: line) {
            let snapshot = await controller.snapshot
            return snapshot.session == nil && snapshot.lastEnding != nil
        }
    }

    /// 网络还在、只是连不上接收端了（车机投屏应用重启或用户下车连上家里 Wi‑Fi）：出过画面之后不再被
    /// `maxReconnects` 提前收场，而是按现有退避一直重试到控制器的两分钟期限为止；到点正常收场、不算失败。
    func testGivingUpOnReconnectingAfterAPictureIsTheSameEndingAndNotAFailure() async throws {
        let rig = Rig(reconnect: Self.impatient)
        try await rig.castUntilPicture()
        let source = try XCTUnwrap(rig.world.captures.latestSource)
        rig.sink.failEveryConnect(TransportError.refused)
        let dropped = rig.clock.scheduledCount
        let droppedAt = rig.clock.now()
        rig.sink.dropSession()
        // 先等控制器看到掉线（钟还没动：掉线就在出画面的那一刻），再边等边拨钟。
        let controller = rig.controller
        try await waitUntil("会话掉了，在重连") {
            guard case .reconnecting? = await controller.snapshot.session?.phase else { return false }
            return true
        }
        // 连着拨过 4 轮退避（已超过 impatient.maxReconnects = 2）：仍应继续重连，不提前收场。
        var extended = Self.impatient
        extended.maxReconnects = 4
        await rig.clock.passEveryBackoff(of: extended, since: dropped)
        await rig.settle()
        guard case .reconnecting? = await controller.snapshot.session?.phase else {
            return XCTFail("跨过 maxReconnects 后应继续在重连，不提前收场")
        }
        XCTAssertGreaterThanOrEqual(rig.sink.connectsBegun, 5, "已跨过 maxReconnects 继续重试")

        // 等满控制器的两分钟期限才收场。
        let remaining = droppedAt.nanos + CastController.receiverReturnLimit.nanos - rig.clock.now().nanos
        rig.clock.advance(by: TimeSpan(nanos: remaining))
        try await rig.waitUntilEnded()

        let snapshot = await rig.controller.snapshot
        XCTAssertEqual(snapshot.lastEnding?.cause, .receiverDidNotReturn)
        XCTAssertNil(snapshot.lastFailure, "出过画面之后只是连不上了：不算失败")
        XCTAssertNil(snapshot.failedPeer)
        try await waitUntil("内容源停了") { source.isStopped }
        let keepAlive = rig.keepAlive
        try await waitUntil("保活停了") { keepAlive.calls == ["willStart", "didEnd"] }
        XCTAssertEqual(rig.ends.count, 1)
        let ended = try XCTUnwrap(rig.ends.first)
        XCTAssertEqual(
            [ended["cause"], ended["why"], ended["frames"]],
            ["receiverDidNotReturn", "limit", "1"])
        XCTAssertEqual(ended["waitedMs"], "120000")
        XCTAssertNil(ended["stage"], "不是失败：没有失败的那一项")

        // 两分钟的那只闹钟已收尾：之后不再多出一笔。
        rig.clock.advance(by: .seconds(300))
        await rig.settle()
        XCTAssertEqual(rig.ends.count, 1)
    }

    /// 车机上的投屏应用崩了重启：默认策略（`maxReconnects = 8`，原约 23 秒即收场）下持续被拒 40 余秒也不收场，
    /// 退避保持 5 秒封顶不打爆车机；车机应用在两分钟内重启回来即自动接上恢复投屏。
    func testCarAppRestartAfterLongRefusalStillReconnectsWithinTwoMinutes() async throws {
        let policy = ReconnectPolicy()
        let rig = Rig(reconnect: policy)
        try await rig.castUntilPicture()
        rig.sink.failEveryConnect(TransportError.refused)
        let dropped = rig.clock.scheduledCount
        rig.sink.dropSession()
        let controller = rig.controller
        try await waitUntil("会话掉了，在重连") {
            guard case .reconnecting? = await controller.snapshot.session?.phase else { return false }
            return true
        }

        // 连续失败 12 次（0.25 + 0.5 + 1 + 2 + 4 + 5×7 = 42.75 秒，远超旧 8 次 / 23 秒上限）。
        var mark = dropped
        for failures in 1...12 {
            let nap = VirtualClock.backoff(of: policy, afterFailures: failures)
            mark = await rig.clock.pass(nap, armedSince: mark, "第 \(failures) 次退避")
        }
        try await waitUntil("跨过 8 次上限后仍在重连") { rig.sink.connectsBegun >= 13 }
        guard case .reconnecting? = await controller.snapshot.session?.phase else {
            return XCTFail("车机重启 42.75 秒仍在两分钟内，不应提前收场")
        }
        XCTAssertTrue(rig.ends.isEmpty)

        // 第 13 次退避期间车机投屏应用重启完成：下一次重试即恢复投屏，两分钟期限作废。
        rig.sink.failEveryConnect(nil)
        let nextNap = VirtualClock.backoff(of: policy, afterFailures: 13)
        XCTAssertEqual(nextNap, policy.maxBackoff, "退避封顶 5 秒")
        await rig.clock.pass(nextNap, armedSince: mark, "车机恢复后的下一次重试")
        let sink = rig.sink
        try await waitUntil("车机重启回来后自动恢复投屏") {
            isStreaming(await controller.snapshot) && sink.connects == 2
        }
        rig.clock.advance(by: CastController.receiverReturnLimit)
        await rig.settle()
        let afterReconnect = await controller.snapshot
        XCTAssertTrue(isStreaming(afterReconnect), "连回来后两分钟期限已取消")
        XCTAssertTrue(rig.ends.isEmpty)
        await controller.stopCasting()
    }

    /// 跨过 `maxReconnects` 继续重连期间用户点停止：当场停下，不再重试。
    func testStoppingDuringExtendedReconnectEndsImmediately() async throws {
        let policy = ReconnectPolicy()
        let rig = Rig(reconnect: policy)
        try await rig.castUntilPicture()
        rig.sink.failEveryConnect(TransportError.refused)
        let dropped = rig.clock.scheduledCount
        rig.sink.dropSession()
        var mark = dropped
        for failures in 1...10 {
            let nap = VirtualClock.backoff(of: policy, afterFailures: failures)
            mark = await rig.clock.pass(nap, armedSince: mark, "第 \(failures) 次退避")
        }
        let controller = rig.controller
        guard case .reconnecting? = await controller.snapshot.session?.phase else {
            return XCTFail("停前应在重连")
        }
        await controller.stopCasting()
        let snapshot = await controller.snapshot
        XCTAssertNil(snapshot.session)
        XCTAssertEqual(snapshot.lastEnding?.cause, .stoppedInApp)
        let connectsAtStop = rig.sink.connectsBegun

        rig.clock.advance(by: .seconds(300))
        await rig.settle()
        XCTAssertEqual(rig.sink.connectsBegun, connectsAtStop, "用户点停后不再发起重连")
        XCTAssertEqual(rig.ends.map { $0["cause"] }, ["stoppedInApp"])
    }

    /// 车机浏览器重新监听不放开 `maxReconnects`：出过画面后监听口失效连着重连失败仍按 `maxReconnects` 收场，不等两分钟。
    func testBrowserReceiverStillHonorsMaxReconnectsAfterAPicture() async throws {
        let browserPeer = DiscoveredPeer(
            id: "browser-receiver", name: "车机浏览器", sinkID: SinkID("browser.receiver"), identity: "browser")
        let rig = Rig(reconnect: Self.impatient, sink: HeldSink(announcing: browserPeer))
        try await rig.castUntilPicture()
        rig.sink.failEveryConnect(TransportError.closed)
        let dropped = rig.clock.scheduledCount
        rig.sink.dropSession()
        try await waitUntilGivenUp(rig, since: dropped)

        let ended = try XCTUnwrap(rig.ends.first)
        XCTAssertEqual([ended["cause"], ended["why"]], ["receiverDidNotReturn", "retries"])
        let waited = try XCTUnwrap(ended["waitedMs"].flatMap(Int.init))
        XCTAssertLessThan(waited, 120_000, "浏览器模式仍按 maxReconnects 收场，不等两分钟")
    }

    /// 「接收端不在了」的每一种连不上都一样：出过画面后跨过 `maxReconnects` 继续重试，直到两分钟期限收场、不算失败。
    func testEveryWayOfNotReachingTheReceiverAfterAPictureEndsTheSameWay() async throws {
        let ways: [(error: any Error, reason: String)] = [
            (TransportError.refused, "receiverUnreachable"),
            (TransportError.timedOut, "receiverNotResponding"),
            (TransportError.closed, "connectionLost"),
            (ProtocolError.timedOut("握手"), "receiverNotResponding"),
        ]
        for way in ways {
            let rig = Rig(reconnect: Self.impatient)
            try await rig.castUntilPicture()
            rig.sink.failEveryConnect(way.error)
            let dropped = rig.clock.scheduledCount
            rig.sink.dropSession()
            var extended = Self.impatient
            extended.maxReconnects = 3
            await rig.clock.passEveryBackoff(of: extended, since: dropped)
            await rig.settle()
            let stillActive = await rig.controller.snapshot.session
            XCTAssertNotNil(stillActive, "\(way.reason)：跨过 maxReconnects 仍继续重试")
            rig.clock.advance(by: CastController.receiverReturnLimit)
            try await rig.waitUntilEnded()
            let snapshot = await rig.controller.snapshot
            XCTAssertEqual(snapshot.lastEnding?.cause, .receiverDidNotReturn, way.reason)
            XCTAssertNil(snapshot.lastFailure, way.reason)
            XCTAssertEqual(rig.ends.first?["why"], "limit", way.reason)
        }
    }

    /// 接收端答应了邀请却不连回来（它以为上一条会话还连着）：它就在跟前、还在应答，不是「不在了」——照旧是
    /// 失败，用户要看到「在车机上退出再打开投屏应用」那句话。
    func testAReceiverThatAnswersButNeverCallsBackIsStillAFailure() async throws {
        let rig = Rig(reconnect: Self.impatient)
        try await rig.castUntilPicture()
        rig.sink.failEveryConnect(SinkConnectError.invitedButNoCallback(invitesSent: 3, invitesAccepted: 3))
        let dropped = rig.clock.scheduledCount
        rig.sink.dropSession()
        try await waitUntilGivenUp(rig, since: dropped)
        let snapshot = await rig.controller.snapshot
        XCTAssertEqual(snapshot.lastFailure?.reason, .receiverDidNotCallBack)
        XCTAssertEqual(rig.ends.first?["cause"], "failed")
    }

    /// 等到了期限的那一种，记录里写的是 `why=limit`、没有失败原因。
    func testTheLimitAndTheRetriesAreToldApartInTheRecord() async throws {
        let rig = Rig()
        try await rig.castUntilPicture()
        try await rig.loseTheLink()
        rig.clock.advance(by: .seconds(120))
        try await rig.waitUntilEnded()
        let ended = try XCTUnwrap(rig.ends.first)
        XCTAssertEqual(
            [ended["cause"], ended["why"], ended["waitedMs"]], ["receiverDidNotReturn", "limit", "120000"])
        XCTAssertNil(ended["reason"])
        XCTAssertNil(ended["detail"])
    }

    /// 还没出过画面就连不上的，照旧算失败：这一次投屏没成，用户要知道为什么。
    func testGivingUpBeforeAnyPictureIsStillAFailure() async throws {
        let rig = Rig(reconnect: Self.impatient)
        await rig.controller.startDiscovery()
        let (controller, world, sink) = (rig.controller, rig.world, rig.sink)
        try await waitUntil("接收端出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
        await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
        try await waitUntil("连上了，内容源起来了，还没出过画面") {
            sink.connects == 1 && world.captures.latestSource?.isStarted == true
        }
        sink.failEveryConnect(TransportError.refused)
        let dropped = rig.clock.scheduledCount
        sink.dropSession()
        try await waitUntilGivenUp(rig, since: dropped)

        let snapshot = await rig.controller.snapshot
        let failure = try XCTUnwrap(snapshot.lastFailure, "没出过画面：是失败")
        XCTAssertEqual(failure.reason, .receiverUnreachable)
        XCTAssertEqual(rig.ends.first?["cause"], "failed")
    }

    /// 出过画面之后重连，接收端明确拒绝了（不是连不上）：那是真出了问题，照旧算失败。
    func testBeingRejectedWhileReconnectingIsStillAFailure() async throws {
        let rig = Rig(reconnect: Self.impatient)
        try await rig.castUntilPicture()
        rig.sink.failEveryConnect(ProtocolError.authenticationFailed("不认这台手机"))
        let dropped = rig.clock.scheduledCount
        rig.sink.dropSession()
        try await waitUntilGivenUp(rig, since: dropped)

        let snapshot = await rig.controller.snapshot
        XCTAssertEqual(snapshot.lastFailure?.reason, .rejectedByReceiver)
        XCTAssertEqual(rig.ends.first?["cause"], "failed")
    }
}
