import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

/// 按先后记事的本子：保活和接收端都往上面写，用例看的是先后。
private final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []

    func add(_ entry: String) { lock.withLock { entries.append(entry) } }
    var all: [String] { lock.withLock { entries } }
    /// 只看保活那几样（去连接收端的那一笔不算）。
    var keepAlive: [String] { all.filter { $0 != "connect" } }
}

/// 听用例指挥的保活：每次被叫都记在本子上；可以让头一次「要开始了」停着不返回，到 `release()` 为止
/// （只停头一次，之后再被叫照常返回）；进后台时怎么答可以定。
private final class ScriptedKeepAlive: CastKeepAlive, @unchecked Sendable {
    let log = EventLog()
    private let lock = NSLock()
    private var alive = true
    private var holdsNextStart: Bool
    private let gate = AsyncStream<Never>.makeStream()

    init(holdsStart: Bool = false) {
        holdsNextStart = holdsStart
    }

    func answerInBackground(_ alive: Bool) { lock.withLock { self.alive = alive } }
    func release() { gate.continuation.finish() }

    func castWillStart() async {
        log.add("willStart")
        let held = lock.withLock { () -> Bool in
            defer { holdsNextStart = false }
            return holdsNextStart
        }
        guard held else { return }
        for await _ in gate.stream {}
        log.add("willStart.returned")
    }

    func castDidEnd() async { log.add("didEnd") }

    func appDidEnterBackgroundWhileCasting() async -> Bool {
        log.add("background")
        return lock.withLock { alive }
    }

    func appWillEnterForegroundWhileCasting() async { log.add("foreground") }
}

/// 包一层的接收端：去连的那一下记在本子上，别的照里面那个。
private struct LoggingSink: ProjectionSink {
    let inner: BreakableSink
    let log: EventLog

    var id: SinkID { inner.id }
    var capabilities: SinkCapabilities { inner.capabilities }
    func discover(env: RuntimeEnv) -> AsyncStream<DiscoveredPeer> { inner.discover(env: env) }

    func peerEvents(env: RuntimeEnv) -> AsyncThrowingStream<PeerEvent, any Error> {
        inner.peerEvents(env: env)
    }

    func connect(to peer: DiscoveredPeer, env: RuntimeEnv) async throws -> any SinkSession {
        log.add("connect")
        return try await inner.connect(to: peer, env: env)
    }
}

/// 控制器在哪几个时刻叫保活（`CastKeepAlive`）、先后对不对、保活不听话时投屏和停止还走不走得动。
/// 整条链路是真的：内容源 → 编排器 → 亿连宿 → 虚拟车机；只有保活是听用例指挥的。
final class CastControllerKeepAliveTests: XCTestCase {
    private func controller(
        _ world: World, _ keepAlive: ScriptedKeepAlive, sources: [SourceOption]? = nil
    ) -> CastController {
        CastController(
            CastEnvironment(
                runtime: world.runtime, sinks: [LoggingSink(inner: world.sink, log: keepAlive.log)],
                sources: sources ?? world.sources, store: world.store, keepAlive: keepAlive))
    }

    private func discoverCar(_ world: World, _ controller: CastController) async throws -> ReceiverRow {
        await controller.startDiscovery()
        world.announceCar()
        try await waitUntil("车机出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
        return try unwrap(await controller.snapshot.receivers.rows.first)
    }

    private func startCasting(_ world: World, _ keepAlive: ScriptedKeepAlive) async throws -> CastController {
        let controller = controller(world, keepAlive)
        await controller.cast(to: try await discoverCar(world, controller))
        try await waitUntil("开始出画面") { isStreaming(await controller.snapshot) }
        return controller
    }

    /// 再投一次同一台车机并等到出画面（亿连宿对刚停掉的车机要留 200ms 冷却才再发邀请：等它挂上、拨过它）。
    private func castAgain(_ world: World, _ controller: CastController, sources: Int) async throws {
        let row = try unwrap(await controller.snapshot.receivers.rows.first)
        let mark = world.clock.scheduledCount
        await controller.cast(to: row)
        await world.passTheInviteCooldown(since: mark)
        try await waitUntil("第 \(sources) 次出画面") {
            let snapshot = await controller.snapshot
            return world.captures.count == sources && isStreaming(snapshot)
        }
    }

    // MARK: 起不来的时候留一笔

    /// 一种内容源都没登记（组合根漏了，或者那一块整个裁掉了）：点了车机这一次起不来。记一笔
    /// `cast.start.skipped reason=no_source auto=0`——不记的话用户点了没反应，记录里也什么都没有。
    /// 自动连的那一种（`auto=1`）同一个原因只记一笔，到车机下线为止：不然车机的广播每更新一次就多一笔。
    func testATapThatCannotStartBecauseNoSourceIsRegisteredIsNoted() async throws {
        let world = World()
        world.startCar()
        let controller = CastController(
            CastEnvironment(runtime: world.runtime, sinks: [world.sink], sources: [], store: world.store))
        await controller.cast(to: try await discoverCar(world, controller))
        let said = world.notes.notes(about: "cast.start.skipped").map { note in
            note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
        }
        XCTAssertEqual(said, ["reason=no_source auto=0"])
        XCTAssertEqual(world.notes.notes(about: "cast.start"), [], "没开始：没有开投的那一笔")
        let session = await controller.snapshot.session
        XCTAssertNil(session)
        // 用户点的不挡：再点一次再记一笔。
        let row = try unwrap(await controller.snapshot.receivers.rows.first)
        await controller.cast(to: row)
        XCTAssertEqual(world.notes.notes(about: "cast.start.skipped").count, 2)
        await controller.stopDiscovery()

        // 上次用的那一台出现时自动连的那一次也一样起不来：同一笔，`auto=1`。
        XCTAssertTrue(ReceiverMemory(store: world.store).remember(row.peer), "这台车机有稳定身份，记得住")
        let again = CastController(
            CastEnvironment(runtime: world.runtime, sinks: [world.sink], sources: [], store: world.store))
        await again.startDiscovery()
        let notes = world.notes
        let automatic: @Sendable () -> [String?] = {
            notes.notes(about: "cast.start.skipped").filter { $0["auto"] == "1" }.map { $0["reason"] }
        }
        try await waitUntil("自动连的那一次也记了") { !automatic().isEmpty }
        XCTAssertEqual(automatic(), ["no_source"])
        XCTAssertEqual(notes.notes(about: "cast.start"), [])

        // 自动连的那一种没开始成、膛没退：车机的广播每更新一次都会再试一次、再走到同一处。同一个原因只记一笔。
        world.directory.publish(
            ServiceInstance(
                id: carServiceID, addresses: ["192.168.43.77"], port: 49850,
                txt: ["ec_name": "宽屏车机（已改名）", "port": "10930", "huid": "HU-0001"]))
        try await waitUntil("列表更新了名字") {
            await again.snapshot.receivers.rows.first?.peer.name == "宽屏车机（已改名）"
        }
        XCTAssertEqual(automatic(), ["no_source"], "车机的广播更新了一次：不再记")
        // 它下线又出现是新的一回：再记一笔。
        world.directory.withdraw(carServiceID)
        try await waitUntil("车机下线了") { await again.snapshot.receivers.rows.isEmpty }
        world.announceCar()
        try await waitUntil("再出现：又记了一笔") { automatic() == ["no_source", "no_source"] }
    }

    // MARK: 开始

    /// 一次投屏开始：先叫保活，等它返回了才去连接收端。它还没返回的那一段界面上是「正在连接」。
    func testKeepAliveComesUpBeforeTheReceiverIsConnected() async throws {
        let world = World()
        world.startCar()
        let keepAlive = ScriptedKeepAlive(holdsStart: true)
        let controller = controller(world, keepAlive)
        await controller.cast(to: try await discoverCar(world, controller))
        try await waitUntil("保活被叫了") { keepAlive.log.all == ["willStart"] }
        let waiting = await controller.snapshot.session
        XCTAssertEqual(waiting?.phase, .connecting)
        XCTAssertEqual(keepAlive.log.all, ["willStart"], "保活还没返回：没有去连接收端")

        keepAlive.release()
        try await waitUntil("开始出画面") { isStreaming(await controller.snapshot) }
        XCTAssertEqual(keepAlive.log.all, ["willStart", "willStart.returned", "connect"])
        XCTAssertEqual(world.notes.notes(about: "cast.keepalive.slow"), [], "没有等到时限")
        await controller.stopCasting()
    }

    /// 保活还没返回（编排器还没开始、接收端还没去连）的时候用户关了「投屏时传输声音」：这一遍已经开投了，带不带
    /// 声音是点投屏那一下定的——照旧带，声音照到车机；关掉的从下一次投屏算起。中间内容源
    /// 报了一句「自己在忙什么」，不碍事。
    func testTheSoundSwitchTurnedOffWhileTheCastIsStillStartingCountsFromTheNextCast() async throws {
        let world = World(withAudio: true)
        let car = world.startCar()
        let keepAlive = ScriptedKeepAlive(holdsStart: true)
        let controller = controller(world, keepAlive)
        await controller.cast(to: try await discoverCar(world, controller))
        try await waitUntil("保活被叫了") { keepAlive.log.all == ["willStart"] }

        // 报的是不牵动接收端的那一样（「正在重新连 Wi‑Fi」会让接收端先歇着，那是另一回事）。
        let busy = SourceActivity(isRecallingPhone: true)
        try XCTUnwrap(world.captures.latestSource).report(busy)
        try await waitUntil("快照里看到内容源在忙") { await controller.snapshot.session?.sourceActivity == busy }
        var settings = await controller.snapshot.settings
        settings.sendsAudio = false
        await controller.updateSettings(settings)

        let waiting = await controller.snapshot.session?.audio
        XCTAssertEqual(waiting, .idle, "这一遍开投时开着：快照不跟着开关变")

        keepAlive.release()
        try await waitUntil("开始出画面") { isStreaming(await controller.snapshot) }
        for index in 1...3 { try await world.emitAudio(frames: 882, ptsNanos: Int64(index) * 20_000_000) }
        try await waitUntil("这一遍的声音照到车机") { await car.recorder.audioCount() == 3 }
        let declared = await car.mirror.audioStarts
        XCTAssertEqual(declared, 1, "向车机声明了声音")
        let stops = await car.mirror.audioStops
        XCTAssertEqual(stops, 0, "没有叫车机停声音")
        // 声音到了车机和快照里写「在送」不是同一下：接收端的会话报给编排器、编排器再报给控制器，隔着几步。
        // 所以等到它，不在声音到车机的那一下只读一次。
        try await waitUntil("快照里这一遍的声音在送") { await controller.snapshot.session?.audio == .playing }
        await controller.stopCasting()
    }

    /// 在后台时车机换了布局、内容源跟不上，控制器重新开始了一次（换了编号）：保活那一问按新的编号再记一笔，
    /// 读记录的人在新编号下找得到。
    func testAFormatRestartInTheBackgroundNotesKeepAliveUnderTheNewNumber() async throws {
        let world = World(reformats: false)
        let car = world.startCar()
        let keepAlive = ScriptedKeepAlive()
        let controller = try await startCasting(world, keepAlive)
        try await world.emitFrame(0)
        try await waitUntil("第一帧到了车机") { await car.recorder.videoCount() == 1 }
        await controller.applicationDidEnterBackground()
        try await waitUntil("进后台时问过了") {
            world.notes.notes(about: "cast.keepalive.background").map { $0["n"] } == ["1"]
        }

        await car.reconfigure(width: 2348, height: 816)
        try await waitUntil("重新开始的那一次也记了一笔") {
            world.notes.notes(about: "cast.keepalive.background").map { $0["n"] } == ["1", "2"]
        }
        XCTAssertEqual(world.notes.notes(about: "cast.start").map { $0["by"] }, ["user", "format"])
        await controller.stopCasting()
    }

    /// 保活迟迟起不来：这一次投屏只等它到时限（按运行环境的时钟算，这里拨虚拟时钟），到点记一笔、照常投。
    /// 保活是帮忙的，不能因为它投不了屏。
    func testASlowKeepAliveIsOnlyWaitedForUntilTheLimit() async throws {
        let world = World()
        world.startCar()
        let keepAlive = ScriptedKeepAlive(holdsStart: true)
        let controller = controller(world, keepAlive)
        let row = try await discoverCar(world, controller)
        let mark = world.clock.scheduledCount
        await controller.cast(to: row)
        try await waitUntil("保活被叫了") { keepAlive.log.all == ["willStart"] }
        XCTAssertEqual(world.notes.notes(about: "cast.keepalive.slow"), [])

        await world.clock.pass(ControllerLimits.keepAliveStart, armedSince: mark, "等保活起来，只等到时限")
        try await waitUntil("到时限了，接着投，出画面") { isStreaming(await controller.snapshot) }
        XCTAssertEqual(keepAlive.log.all, ["willStart", "connect"], "保活一直没返回，接收端照样连了")
        let slow = world.notes.notes(about: "cast.keepalive.slow")
        XCTAssertEqual(slow.map(\.fields), [[DiagnosticNote.Field("n", "1")]], "只有这一次投屏的编号")
        let failure = await controller.snapshot.lastFailure
        XCTAssertNil(failure)

        await controller.stopCasting()
        keepAlive.release()
        try await waitUntil("卡着的那一下返回之后，后面排着的才送到") { keepAlive.log.all.last == "didEnd" }
        XCTAssertEqual(keepAlive.log.all, ["willStart", "connect", "willStart.returned", "didEnd"])
    }

    /// 保活卡着不返回的时候用户点停止：停止照常很快返回，也不会在停止之后再去连接收端。
    func testAKeepAliveThatNeverComesUpDoesNotHoldUpStopping() async throws {
        let world = World()
        world.startCar()
        let keepAlive = ScriptedKeepAlive(holdsStart: true)
        let controller = controller(world, keepAlive)
        await controller.cast(to: try await discoverCar(world, controller))
        try await waitUntil("保活被叫了") { keepAlive.log.all == ["willStart"] }

        let stopped = await raceAgainstTimeout(seconds: 20) { await controller.stopCasting() }
        guard case .value = stopped else { return XCTFail("停止没有在时限内返回：\(stopped)") }
        let snapshot = await controller.snapshot
        XCTAssertNil(snapshot.session)
        XCTAssertEqual(snapshot.lastEnding?.cause, .stoppedInApp)
        XCTAssertEqual(world.notes.notes(about: "cast.keepalive.slow"), [], "是用户停的，不是等到了时限")

        keepAlive.release()
        try await waitUntil("卡着的那一下返回之后，「结束了」送到") { keepAlive.log.all.last == "didEnd" }
        XCTAssertEqual(keepAlive.log.all, ["willStart", "willStart.returned", "didEnd"], "没有去连过接收端")
    }

    /// 还在等保活起来的那两秒里用户就点了停止：这一次一回都不去连接收端（车机不该收到一次邀请）。
    /// 编排器要是放在一个不跟着取消走的任务里跑，就会先去连一下才被叫停（出过一回，看谁跑得快，
    /// 所以这里连做 40 遍）。
    func testStoppingWhileKeepAliveIsStillComingUpNeverContactsTheReceiver() async throws {
        for round in 1...40 {
            let world = World()
            world.startCar()
            let keepAlive = ScriptedKeepAlive(holdsStart: true)
            let controller = controller(world, keepAlive)
            await controller.cast(to: try await discoverCar(world, controller))
            try await waitUntil("第 \(round) 遍：保活被叫了") { keepAlive.log.all == ["willStart"] }

            await controller.stopCasting()
            keepAlive.release()
            try await waitUntil("第 \(round) 遍：「结束了」送到") { keepAlive.log.all.last == "didEnd" }
            XCTAssertEqual(
                keepAlive.log.all, ["willStart", "willStart.returned", "didEnd"],
                "第 \(round) 遍：没有去连过接收端")
            guard keepAlive.log.all.contains("connect") else { continue }
            return
        }
    }

    /// 一个时刻卡着没返回，后面的就排着、不会越过它：停止之后的「结束了」、再投一次的「要开始了」都要等
    /// 前面那一下返回才送到。各送各的话，先后就没有保证了（会出现正投着而保活被停掉）。
    /// 代价也在这里看得到：保活卡住之后，每一次投屏开始都要白等到时限。
    func testWhileOneMomentIsStuckTheLaterOnesWaitTheirTurn() async throws {
        let world = World()
        world.startCar()
        let keepAlive = ScriptedKeepAlive(holdsStart: true)
        let controller = controller(world, keepAlive)
        await controller.cast(to: try await discoverCar(world, controller))
        try await waitUntil("保活被叫了") { keepAlive.log.all == ["willStart"] }
        let stopped = await raceAgainstTimeout(seconds: 20) { await controller.stopCasting() }
        guard case .value = stopped else { return XCTFail("停止没有在时限内返回：\(stopped)") }

        // 再投一次：它的「要开始了」排在卡着的那一下后面，等到时限就不等了，出画面。（头一次还没连上车机就
        // 停了，没有对它的冷却要等：这里等的是保活的那只时限。）
        let row = try unwrap(await controller.snapshot.receivers.rows.first)
        let again = world.clock.scheduledCount
        await controller.cast(to: row)
        await world.clock.pass(ControllerLimits.keepAliveStart, armedSince: again, "等保活起来，只等到时限")
        try await waitUntil("第 2 次出画面") {
            let snapshot = await controller.snapshot
            return world.captures.count == 2 && isStreaming(snapshot)
        }
        XCTAssertEqual(
            keepAlive.log.all, ["willStart", "connect"],
            "卡着的那一下还没返回：「结束了」和第二次的「要开始了」都还排着，一个也没送到")
        XCTAssertEqual(world.notes.notes(about: "cast.keepalive.slow").map { $0["n"] }, ["2"])

        keepAlive.release()
        try await waitUntil("排着的按先后送到") {
            keepAlive.log.keepAlive == ["willStart", "willStart.returned", "didEnd", "willStart"]
        }
        await controller.stopCasting()
        try await waitUntil("「结束了」送到") { keepAlive.log.all.last == "didEnd" }
        XCTAssertEqual(
            keepAlive.log.keepAlive, ["willStart", "willStart.returned", "didEnd", "willStart", "didEnd"])
    }

    // MARK: 结束

    /// 用户点停止：告诉保活一次。再点一次停止（已经没在投）不再告诉。
    func testStoppingTellsKeepAliveOnce() async throws {
        let world = World()
        world.startCar()
        let keepAlive = ScriptedKeepAlive()
        let controller = try await startCasting(world, keepAlive)
        XCTAssertEqual(keepAlive.log.all, ["willStart", "connect"])

        await controller.stopCasting()
        await controller.stopCasting()
        // 「结束了」是排着队送的；等下一次的「要开始了」到了，前面有几个「结束了」就定了。
        try await castAgain(world, controller, sources: 2)
        XCTAssertEqual(keepAlive.log.keepAlive, ["willStart", "didEnd", "willStart"])
        await controller.stopCasting()
    }

    /// 投屏失败了（内容源起不来）：也告诉保活，不会让它一直开着。
    func testAFailedCastTellsKeepAliveItEnded() async throws {
        let world = World()
        world.startCar()
        let keepAlive = ScriptedKeepAlive()
        let unavailable = UnavailableSource()
        let controller = controller(
            world, keepAlive, sources: [SourceOption(id: unavailable.id) { unavailable }])
        await controller.cast(to: try await discoverCar(world, controller))
        try await waitUntil("这一次以失败结束") {
            let snapshot = await controller.snapshot
            return snapshot.session == nil && snapshot.lastFailure != nil
        }
        try await waitUntil("「结束了」送到") { keepAlive.log.all.last == "didEnd" }
        XCTAssertEqual(keepAlive.log.keepAlive, ["willStart", "didEnd"])
    }

    /// 出过画面之后内容自己结束：同样告诉保活。
    func testACastThatEndsByItselfTellsKeepAliveItEnded() async throws {
        let world = World()
        let car = world.startCar()
        let keepAlive = ScriptedKeepAlive()
        let controller = try await startCasting(world, keepAlive)
        try await world.emitFrame(0)
        try await waitUntil("第一帧到了车机") { await car.recorder.videoCount() == 1 }

        world.captures.latestCapture?.finish()
        try await waitUntil("会话结束") { await controller.snapshot.session == nil }
        let cause = await controller.snapshot.lastEnding?.cause
        XCTAssertEqual(cause, .sourceFinished)
        try await waitUntil("「结束了」送到") { keepAlive.log.all.last == "didEnd" }
        XCTAssertEqual(keepAlive.log.all, ["willStart", "connect", "didEnd"])
    }

    /// 正投着改投（这里是再点一次同一台）：先「结束了」、后「要开始了」，不会倒过来——倒过来的话
    /// 就是正投着而保活被停掉了。
    func testCastingAgainWhileCastingEndsTheOldOneBeforeStartingTheNew() async throws {
        let world = World()
        world.startCar()
        let keepAlive = ScriptedKeepAlive()
        let controller = try await startCasting(world, keepAlive)

        try await castAgain(world, controller, sources: 2)
        XCTAssertEqual(keepAlive.log.keepAlive, ["willStart", "didEnd", "willStart"])
        await controller.stopCasting()
        try await waitUntil("「结束了」送到") { keepAlive.log.all.last == "didEnd" }
        XCTAssertEqual(keepAlive.log.keepAlive, ["willStart", "didEnd", "willStart", "didEnd"])
    }

    /// 车机换了布局、内容源跟不上，控制器自己停了重来：对保活来说这中间一直在投，两头都不叫。
    func testARestartForANewLayoutIsStillTheSameCastToKeepAlive() async throws {
        let world = World(reformats: false)
        let car = world.startCar()
        let keepAlive = ScriptedKeepAlive()
        let controller = try await startCasting(world, keepAlive)
        try await world.emitFrame(0)
        try await waitUntil("第一帧到了车机") { await car.recorder.videoCount() == 1 }

        car.setRequestedSize(width: 2348, height: 816)
        // 断了 → 退避 → 连回来谈成的是新尺寸，内容源跟不上 → 控制器停了重来，再去连同一台车机要等满冷却。
        let dropped = world.dropTheSession()
        let reconnecting = await world.clock.pass(
            ReconnectPolicy().backoff, armedSince: dropped, "会话断了，重连前的退避")
        await world.passTheInviteCooldown(since: reconnecting)
        try await waitUntil("控制器重新开始的那一次出画面") {
            let snapshot = await controller.snapshot
            return world.captures.count == 2 && isStreaming(snapshot)
        }
        XCTAssertEqual(world.notes.notes(about: "cast.start").map { $0["by"] }, ["user", "format"])
        XCTAssertEqual(keepAlive.log.keepAlive, ["willStart"], "重来的这一次没有再叫")

        await controller.stopCasting()
        try await waitUntil("「结束了」送到") { keepAlive.log.all.last == "didEnd" }
        XCTAssertEqual(keepAlive.log.keepAlive, ["willStart", "didEnd"])
    }

    // MARK: 进后台

    /// 正投着进后台：问保活一声，它怎么答就记成什么（只有 0 / 1 和这一次投屏的编号）。
    /// 保不住时投屏不停——停不停还没定，现在只记。
    /// 正投着回到前台：也叫保活一声（在后台被打断过、没恢复的这时候恢复）。
    func testGoingToTheBackgroundWhileCastingAsksKeepAliveAndNotesTheAnswer() async throws {
        let world = World()
        world.startCar()
        let keepAlive = ScriptedKeepAlive()
        let controller = try await startCasting(world, keepAlive)

        await controller.applicationDidEnterBackground()
        try await waitUntil("答案记下了") { world.notes.notes(about: "cast.keepalive.background").count == 1 }
        await controller.applicationWillEnterForeground()
        keepAlive.answerInBackground(false)
        await controller.applicationDidEnterBackground()
        try await waitUntil("第二次的答案记下了") {
            world.notes.notes(about: "cast.keepalive.background").count == 2
        }

        let noted = world.notes.notes(about: "cast.keepalive.background").map(\.fields)
        let field = DiagnosticNote.Field.init
        XCTAssertEqual(
            noted, [[field("n", "1"), field("alive", "1")], [field("n", "1"), field("alive", "0")]],
            "只有这两项")
        XCTAssertEqual(keepAlive.log.keepAlive, ["willStart", "background", "foreground", "background"])
        let still = await controller.snapshot
        XCTAssertTrue(isStreaming(still), "保不住也不停投屏")
        XCTAssertNil(still.lastEnding)
        await controller.stopCasting()
    }

    /// 没在投的时候进后台、回前台：不问，不叫，也不记。
    func testGoingToTheBackgroundWhileNotCastingDoesNotAsk() async throws {
        let world = World()
        world.startCar()
        let keepAlive = ScriptedKeepAlive()
        let controller = controller(world, keepAlive)
        let row = try await discoverCar(world, controller)

        await controller.applicationDidEnterBackground()
        await controller.applicationWillEnterForeground()
        // 问的话是排着队送的；等后面这一次的「要开始了」到了，前面有没有问过就定了。
        await controller.cast(to: row)
        try await waitUntil("开始出画面") { isStreaming(await controller.snapshot) }
        XCTAssertEqual(keepAlive.log.all, ["willStart", "connect"])
        XCTAssertEqual(world.notes.notes(about: "cast.keepalive.background"), [])
        await controller.stopCasting()
    }

    /// 少见：投屏是 App 已经在后台时才开始的。进后台的那一下没有在投的、没问过，开始时补问。
    func testACastThatStartsWhileAlreadyInTheBackgroundAsksToo() async throws {
        let world = World()
        world.startCar()
        let keepAlive = ScriptedKeepAlive()
        let controller = controller(world, keepAlive)
        let row = try await discoverCar(world, controller)

        await controller.applicationDidEnterBackground()
        await controller.cast(to: row)
        try await waitUntil("答案记下了") { world.notes.notes(about: "cast.keepalive.background").count == 1 }
        XCTAssertEqual(keepAlive.log.keepAlive, ["willStart", "background"], "先「要开始了」，再问")
        let noted = try XCTUnwrap(world.notes.notes(about: "cast.keepalive.background").first)
        XCTAssertEqual([noted["n"], noted["alive"]], ["1", "1"])
        await controller.stopCasting()
    }

    // MARK: 不接保活

    /// 不接保活（组合根漏了那一项，别的用例也都是不接的）：投屏照旧，保活的那三样记录没有——只在投着退到后台
    /// 时留一笔 `cast.keepalive.background n= alive=0 why=unwired`。不留的话记录里什么都没有，分不出是没退到
    /// 后台，还是退了、没有保活可问。没在投的时候退到后台不记。
    func testWithoutKeepAliveOnlyTheMissingWiringIsNotedWhenACastGoesToTheBackground() async throws {
        let world = World()
        world.startCar()
        let controller = world.controller()
        await controller.applicationDidEnterBackground()
        XCTAssertEqual(world.notes.topics.filter { $0.hasPrefix("cast.keepalive") }, [], "没在投：不记")
        await controller.applicationWillEnterForeground()

        await controller.startDiscovery()
        world.announceCar()
        try await waitUntil("车机出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
        await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
        try await waitUntil("开始出画面") { isStreaming(await controller.snapshot) }
        await controller.applicationDidEnterBackground()
        await controller.stopCasting()
        XCTAssertEqual(
            world.notes.topics.filter { $0.hasPrefix("cast.keepalive") }, ["cast.keepalive.background"])
        let said = world.notes.notes(about: "cast.keepalive.background").map { note in
            note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
        }
        XCTAssertEqual(said, ["n=1 alive=0 why=unwired"])
    }
}
