import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

/// 设置里「实验功能」那一组拨成了什么，控制器什么时候告诉外面（`CastEnvironment.experimentsChanged`）：
/// 造内容源的那一下、常驻的接收端是从 `CurrentExperiments` 当场读的，它里面的值全靠这一声来换。
final class CastControllerExperimentsTests: XCTestCase {
    private final class Heard: @unchecked Sendable {
        private let lock = NSLock()
        private var told: [ExperimentChoices] = []

        func add(_ choices: ExperimentChoices) { lock.withLock { told.append(choices) } }
        var all: [[String]] { lock.withLock { told.map { $0.summary() } } }
    }

    /// 每造一个内容源，控制器带给它的「这一遍的声音经不经投屏走」（`SourceRequest.carriesAudio`）。
    private final class Carried: @unchecked Sendable {
        private let lock = NSLock()
        private var told: [Bool] = []

        func add(_ carriesAudio: Bool) { lock.withLock { told.append(carriesAudio) } }
        var all: [Bool] { lock.withLock { told } }
    }

    /// 一起来（读出存档的那一下）就说一次——控制器建好的时候盒子里已经是存着的那一份，自动连上的头一次投屏
    /// 也读得到；之后这一组有变才再说，改别的设置、原样再交一遍都不说。
    func testTheEnvironmentHearsTheArchivedChoicesAtStartAndThenOnlyRealChanges() async {
        let store = InMemoryKeyValueStore()
        SettingsStore(store: store).save(CastSettings(cornerMasks: true))
        let world = World(store: store)
        let heard = Heard()
        let current = CurrentExperiments()
        XCTAssertFalse(current.isOn(Experiments.cornerMasks), "还没人告诉它")
        var environment = CastEnvironment(
            runtime: world.runtime, sinks: [world.sink], sources: world.sources, store: world.store)
        environment.experimentsChanged = { choices in
            heard.add(choices)
            current.replace(with: choices)
        }
        let controller = CastController(environment)
        XCTAssertEqual(heard.all, [[Experiments.cornerMasks]], "建好的那一刻已经说过了")
        XCTAssertTrue(current.isOn(Experiments.cornerMasks))

        var settings = await controller.snapshot.settings
        XCTAssertTrue(settings.cornerMasks)
        settings.maxFrameRate = 30
        await controller.updateSettings(settings)
        XCTAssertEqual(heard.all.count, 1, "改的是别的设置")

        settings.experiments.set(Experiments.cornerMasks, on: false)
        await controller.updateSettings(settings)
        XCTAssertEqual(heard.all, [[Experiments.cornerMasks], []])
        XCTAssertFalse(current.isOn(Experiments.cornerMasks))
        XCTAssertEqual(SettingsStore(store: store).load().experiments, ExperimentChoices(), "也存下了")

        await controller.updateSettings(settings)
        XCTAssertEqual(heard.all.count, 2, "原样再交一遍")
    }

    private struct NothingToTryWith: Error, CustomStringConvertible {
        let description: String
    }

    /// 这几条拿正在试的表里的项当素材（控制器认的就是那张表）。表是越缩越短的：哪一天里面没有合用的项了，
    /// 这几条红在这里，写着该怎么办——跟着一起改，不是悄悄不跑。
    private func anySwitch(
        _ what: String = "开关", whenGone: String = "换成几选一的项来验，或者这一组整个收掉时连这几条一起删",
        where wanted: (Experiment) -> Bool = { _ in true }
    ) throws -> Experiment {
        guard let item = Experiments.all.first(where: { $0.kind == .toggle && wanted($0) }) else {
            throw NothingToTryWith(description: "正在试的表里没有\(what)了：\(whenGone)")
        }
        return item
    }

    private func settle() async {
        for _ in 0..<200 { await Task.yield() }
    }

    /// 拨成了什么记进现场记录（`experiments.on`）：起来时存着拨过的记一笔，每一遍投屏开始时记一笔（带这一遍的
    /// 编号，单看这一遍的记录就知道开着什么），每次改动记一笔——都拨回去了也记，写 `on=-`。
    func testWhatIsSwitchedOnIsNotedAtLaunchAtEachCastAndAtEveryChange() async throws {
        let item = try anySwitch()
        let store = InMemoryKeyValueStore()
        var archived = CastSettings()
        archived.experiments.set(item.id, on: true)
        SettingsStore(store: store).save(archived)
        let world = World(store: store)
        let sink = HeldSink()
        let controller = CastController(
            CastEnvironment(runtime: world.runtime, sinks: [sink], sources: world.sources, store: world.store)
        )
        let notes = world.notes
        let noted: @Sendable () -> [String] = {
            notes.notes(about: "experiments.on").map { note in
                ["at", "n", "on"].compactMap { key in note[key].map { "\(key)=\($0)" } }.joined(
                    separator: " ")
            }
        }
        XCTAssertEqual(noted(), ["at=launch on=\(item.id)"])

        await controller.startDiscovery()
        try await waitUntil("接收端出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
        await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
        try await waitUntil("这一遍开始了") { notes.notes(about: "cast.start").count == 1 }
        let number = try XCTUnwrap(notes.notes(about: "cast.start").first?["n"])
        try await waitUntil("这一遍开着什么也记了") { noted().count == 2 }
        XCTAssertEqual(noted().last, "at=cast n=\(number) on=\(item.id)")
        await controller.stopCasting()

        var settings = await controller.snapshot.settings
        settings.experiments.set(item.id, on: false)
        await controller.updateSettings(settings)
        XCTAssertEqual(noted().last, "at=changed on=-", "拨回去也是一笔")
        settings.maxFrameRate = 30
        await controller.updateSettings(settings)
        XCTAssertEqual(noted().count, 3, "改别的设置不记")
    }

    /// 一项都没拨过的（绝大多数时候）：起来、投一遍都不多记这一笔。
    func testNothingIsNotedWhileEverythingIsAtItsDefault() async throws {
        let world = World()
        let sink = HeldSink()
        let controller = CastController(
            CastEnvironment(runtime: world.runtime, sinks: [sink], sources: world.sources, store: world.store)
        )
        await controller.startDiscovery()
        try await waitUntil("接收端出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
        await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
        try await waitUntil("连上了") { sink.connects == 1 }
        await controller.stopCasting()
        XCTAssertEqual(world.notes.notes(about: "experiments.on").count, 0)
    }

    /// 环境里没接这一声的（用例里的、别的组合根）：照常起来、照常改设置。
    func testWithoutAListenerNothingElseChanges() async {
        let world = World()
        let controller = world.controller()
        var settings = await controller.snapshot.settings
        settings.experiments.set(Experiments.cornerMasks, on: true)
        await controller.updateSettings(settings)
        let after = await controller.snapshot.settings
        XCTAssertTrue(after.cornerMasks)
    }

    /// 包装 `HeldSink`，记录 `castBegins()` 和 `connect()` 时外部盒子（`CurrentExperiments`）里的值。
    private final class ObservingSink: ProjectionSink, @unchecked Sendable {
        private let inner: HeldSink
        private let current: CurrentExperiments
        private let lock = NSLock()
        private var beganChoices: [ExperimentChoices] = []
        private var connectChoices: [ExperimentChoices] = []

        init(_ inner: HeldSink, current: CurrentExperiments) {
            self.inner = inner
            self.current = current
        }

        var id: SinkID { inner.id }
        var capabilities: SinkCapabilities { inner.capabilities }
        var wantsGoodbyeBeforeLinkLoss: Bool { inner.wantsGoodbyeBeforeLinkLoss }
        var seenAtCastBegins: [ExperimentChoices] { lock.withLock { beganChoices } }
        var seenAtConnect: [ExperimentChoices] { lock.withLock { connectChoices } }

        func discover(env: RuntimeEnv) -> AsyncStream<DiscoveredPeer> { inner.discover(env: env) }
        func peerEvents(env: RuntimeEnv) -> AsyncThrowingStream<PeerEvent, any Error> {
            inner.peerEvents(env: env)
        }
        func castBegins() {
            lock.withLock { beganChoices.append(current.now) }
            inner.castBegins()
        }
        func connect(to peer: DiscoveredPeer, env: RuntimeEnv) async throws -> any SinkSession {
            lock.withLock { connectChoices.append(current.now) }
            return try await inner.connect(to: peer, env: env)
        }
    }

    /// 实跑出过的一条缝：
    /// 断着网开投 → 内容源已在开投那一刻按「关」造好、阶段在 `waitingForLink` → 这时拨开 `.nextCast` 项
    /// → 存档当场落盘，但所有 `.nextCast` 项冻在开投那一刻不进盒子 → 网回来后接收端 `castBegins()`/`connect()` 读到的与
    /// 内容源完全一致；收场后新值立即可见，下一次投屏两头一致用上新值。
    ///
    /// 「投屏时传输声音」不在实验功能那张表里，可也是开投那一下定的：同一条里一起拨成关，
    /// 这一遍的快照不变（不是「留给手机」），下一次投屏内容源收到的请求才是不带声音、快照才是「留给手机」。
    ///
    /// 这里拨的都是开关：正在试的那张表里现在没有「几选一」的项（原来的那一项撤下了）。几选一照样冻住
    /// 由 `ExperimentsTests.testMergingSelectivelyCopiesOnlyMatchingEffects` 拿它自己摆的表验着。
    /// 原来还顺带看「下次搜索车机时生效」的那一种（`probeCars`）投屏期间照常放行；那一项后来改成了首页上点一下
    /// 才做的「扫描整个网段」，它是那一种效果的最后一项，那一种效果连同拨了就重新找的那一段一起删了。
    func testNextCastExperimentsStayFrozenAcrossSourceSinkAndSnapshotWhenToggledWhileWaitingForLink()
        async throws
    {
        let store = InMemoryKeyValueStore()
        let link = VirtualConnectivityMonitor(initial: .up)
        let world = World(store: store, connectivity: link)
        let held = HeldSink()
        let current = CurrentExperiments()
        let sink = ObservingSink(held, current: current)
        let sourceSeen = Heard()
        let carried = Carried()
        let baseSource = try XCTUnwrap(world.sources.first)
        let observedSource = SourceOption(id: baseSource.id) { request in
            sourceSeen.add(current.now)
            carried.add(request.carriesAudio)
            return baseSource.make(request)
        }
        var environment = CastEnvironment(
            runtime: world.runtime, sinks: [sink], sources: [observedSource], store: world.store)
        environment.experimentsChanged = { current.replace(with: $0) }
        let controller = CastController(environment)

        await controller.startDiscovery()
        try await waitUntil("接收端出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
        let row = try unwrap(await controller.snapshot.receivers.rows.first)

        // 1. 断网状态下开投：内容源当场构造，编排器停在 waitingForLink（尚未调用 sink.castBegins/connect）。
        link.set(.down)
        await controller.cast(to: row)
        try await waitUntil("进入等网阶段") {
            guard case .waitingForLink? = await controller.snapshot.session?.phase else { return false }
            return true
        }
        XCTAssertEqual(sourceSeen.all.count, 1, "内容源已在开投那一刻造好")
        XCTAssertEqual(sourceSeen.all.last, [])
        XCTAssertEqual(sink.seenAtCastBegins.count, 0, "网还没来，接收端尚未开始连接")
        let waitingSnapshot = await controller.snapshot
        XCTAssertNotEqual(waitingSnapshot.session?.audio, .off(.leftToPhone))
        XCTAssertEqual(carried.all, [true], "开投那一刻「投屏时传输声音」开着")

        // 2. 在 waitingForLink 期间拨动多个 .nextCast 项（默认关的拨开、默认开的 ignoreActivation 拨关），
        // 「投屏时传输声音」拨成关。
        var settings = await controller.snapshot.settings
        settings.sendsAudio = false
        settings.experiments.set(Experiments.videoBackpressure, on: true)
        settings.experiments.set(Experiments.quietWhenSilent, on: true)
        settings.experiments.set(Experiments.ignoreActivation, on: false)
        await controller.updateSettings(settings)

        // 存档当场保存（杀进程不丢）；.nextCast 全部冻结。
        let persisted = SettingsStore(store: store).load().experiments
        XCTAssertTrue(persisted.isOn(Experiments.videoBackpressure), "设置当场存盘")
        XCTAssertFalse(SettingsStore(store: store).load().sendsAudio)
        XCTAssertTrue(persisted.isOn(Experiments.quietWhenSilent))
        XCTAssertFalse(persisted.isOn(Experiments.ignoreActivation), "明确拨成关当场存盘")

        XCTAssertFalse(current.isOn(Experiments.videoBackpressure), ".nextCast 项投屏期不得进盒子")
        XCTAssertFalse(current.isOn(Experiments.quietWhenSilent))
        XCTAssertTrue(current.isOn(Experiments.ignoreActivation), "默认开在投屏期保持冻住")
        let stillWaiting = await controller.snapshot
        XCTAssertNotEqual(stillWaiting.session?.audio, .off(.leftToPhone), "快照保持开投时的值")

        // 3. 网回来：接收端这时才走 castBegins + connect，读到的必须与内容源、快照一致（默认态：ignoreActivation 为开）。
        link.set(.up)
        try await waitUntil("接收端连上了") { held.connects == 1 }
        XCTAssertEqual(sink.seenAtCastBegins.count, 1)
        XCTAssertEqual(sink.seenAtConnect.count, 1)
        for seen in [sink.seenAtCastBegins[0], sink.seenAtConnect[0]] {
            XCTAssertFalse(seen.isOn(Experiments.videoBackpressure), "接收端不得看到中途新拨的值")
            XCTAssertFalse(seen.isOn(Experiments.quietWhenSilent))
            XCTAssertTrue(seen.isOn(Experiments.ignoreActivation), "未拨过时接收端拿到的 ignoreActivation 默认为开")
        }

        // 4. 停止投屏：收场当场把延迟的 .nextCast 改动放进盒子。
        await controller.stopCasting()
        XCTAssertTrue(current.isOn(Experiments.videoBackpressure), "收场后新值立即进入盒子")
        XCTAssertTrue(current.isOn(Experiments.quietWhenSilent))
        XCTAssertFalse(current.isOn(Experiments.ignoreActivation), "收场后明确关闭的 ignoreActivation 立即生效")

        // 5. 第二次投屏：内容源、接收端一致用上新值；这一遍的声音留给手机。
        await controller.cast(to: row)
        try await waitUntil("第二次投屏连上了") { held.connects == 2 }
        XCTAssertEqual(sourceSeen.all.count, 2)
        XCTAssertTrue(sourceSeen.all[1].contains(Experiments.videoBackpressure))
        XCTAssertTrue(sourceSeen.all[1].contains(Experiments.quietWhenSilent))
        XCTAssertTrue(sourceSeen.all[1].contains("\(Experiments.ignoreActivation)=off"))
        XCTAssertTrue(sink.seenAtConnect[1].isOn(Experiments.videoBackpressure))
        XCTAssertTrue(sink.seenAtConnect[1].isOn(Experiments.quietWhenSilent))
        XCTAssertFalse(sink.seenAtConnect[1].isOn(Experiments.ignoreActivation), "第二次投屏接收端拿到明确关")
        let secondSnapshot = await controller.snapshot
        XCTAssertEqual(secondSnapshot.session?.audio, .off(.leftToPhone))
        XCTAssertEqual(carried.all, [true, false], "下一次投屏内容源收到的请求才是不带声音")
        await controller.stopCasting()
    }

    /// 投屏中途拨 `.nextCast` 开关后发生同趟断线重连：接收端仍读开投时冻住的值；
    /// 随后投屏非用户主动停止而自然收场（`sessionEnded`）：同样当场把延迟的改动放进盒子。
    func testNextCastExperimentsStayFrozenThroughReconnectAndReleaseWhenSessionEndsNaturally() async throws {
        let link = VirtualConnectivityMonitor(initial: .up)
        let world = World(connectivity: link)
        let held = HeldSink()
        let current = CurrentExperiments()
        let sink = ObservingSink(held, current: current)
        var environment = CastEnvironment(
            runtime: world.runtime, sinks: [sink], sources: world.sources, store: world.store)
        environment.experimentsChanged = { current.replace(with: $0) }
        let controller = CastController(environment)

        await controller.startDiscovery()
        try await waitUntil("接收端出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
        let row = try unwrap(await controller.snapshot.receivers.rows.first)
        await controller.cast(to: row)
        try await waitUntil("首次连上") { held.connects == 1 }
        XCTAssertFalse(sink.seenAtConnect[0].isOn(Experiments.videoBackpressure))

        // 中途拨开 .nextCast 开关并触发同趟重连（会话掉线）。
        var settings = await controller.snapshot.settings
        settings.experiments.set(Experiments.videoBackpressure, on: true)
        await controller.updateSettings(settings)
        XCTAssertFalse(current.isOn(Experiments.videoBackpressure))

        let dropped = world.clock.scheduledCount
        held.dropSession()
        await world.clock.pass(ReconnectPolicy().backoff, armedSince: dropped, "会话断了，重连前的退避")
        try await waitUntil("同趟重连成功") { held.connects == 2 }
        XCTAssertEqual(sink.seenAtConnect.count, 2)
        XCTAssertFalse(sink.seenAtConnect[1].isOn(Experiments.videoBackpressure), "同趟重连仍读开投时冻住的值")

        // 内容源自行结束触发 sessionEnded 自然收场：收场后新值立刻放进盒子。
        world.captures.latestCapture?.finish()
        try await waitUntil("自然收场") { await controller.snapshot.session == nil }
        XCTAssertTrue(current.isOn(Experiments.videoBackpressure), "自然收场同样立即放行延迟的 .nextCast 改动")
    }

    /// 投屏中途拨开 `.nextCast` 开关后车机换尺寸触发 `format` 重来，
    /// 重来那一遍的内容源与 `experiments.on at=cast` 全部沿用本次投屏开投时冻住的旧值；直到真正收场才把新值
    /// 放进盒子。「投屏时传输声音」同理：中途拨成关，重来那一遍的内容源收到的请求还是
    /// 带声音、快照不是「留给手机」——重来不是新的一遍；收场之后再投才是。
    func testFormatRestartKeepsNextCastExperimentsFrozenAcrossSourceSnapshotAndNotes() async throws {
        let link = VirtualConnectivityMonitor(initial: .up)
        let world = World(reformats: false, connectivity: link)
        let held = HeldSink()
        let current = CurrentExperiments()
        let sink = ObservingSink(held, current: current)
        let sourceSeen = Heard()
        let carried = Carried()
        let baseSource = try XCTUnwrap(world.sources.first)
        let observedSource = SourceOption(id: baseSource.id) { request in
            sourceSeen.add(current.now)
            carried.add(request.carriesAudio)
            return baseSource.make(request)
        }
        var environment = CastEnvironment(
            runtime: world.runtime, sinks: [sink], sources: [observedSource], store: world.store)
        environment.experimentsChanged = { current.replace(with: $0) }
        let controller = CastController(environment)

        await controller.startDiscovery()
        try await waitUntil("接收端出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
        let row = try unwrap(await controller.snapshot.receivers.rows.first)
        await controller.cast(to: row)
        try await waitUntil("首次连上且内容源起来") {
            held.connects == 1 && world.captures.latestSource?.isStarted == true
        }
        try await world.emitFrame(0)
        try await waitUntil("出画面") { isStreaming(await controller.snapshot) }

        // 投屏中途拨开两项 .nextCast 开关，「投屏时传输声音」拨成关。
        var settings = await controller.snapshot.settings
        settings.sendsAudio = false
        settings.experiments.set(Experiments.videoBackpressure, on: true)
        settings.experiments.set(Experiments.cornerMasks, on: true)
        await controller.updateSettings(settings)

        // 车机换尺寸并掉线 → 重连后谈成新尺寸，不能在线换尺寸的内容源触发 format restart。
        held.setFormat(
            NegotiatedFormat(width: 1920, height: 1080, fps: 30, videoCodec: .h264, hasAudio: false))
        let dropped = world.clock.scheduledCount
        held.dropSession()
        await world.clock.pass(ReconnectPolicy().backoff, armedSince: dropped, "会话断了，重连前的退避")
        try await waitUntil("换格式重来已起第二遍") {
            world.notes.notes(about: "cast.start").map { $0["by"] } == ["user", "format"]
                && held.connects >= 3
        }

        XCTAssertEqual(sourceSeen.all, [[], []], "重来那一遍内容源读到的仍是开投冻住的旧值")
        XCTAssertEqual(carried.all, [true, true], "重来那一遍内容源收到的请求还是带声音")
        let restarted = await controller.snapshot
        XCTAssertNotEqual(restarted.session?.audio, .off(.leftToPhone), "重来那一遍快照仍沿用旧值")
        let castExperimentNotes = world.notes.notes(about: "experiments.on").filter { $0["at"] == "cast" }
        XCTAssertEqual(castExperimentNotes.count, 0, "重来那一遍不得把未生效的新值记进 at=cast")
        XCTAssertFalse(current.isOn(Experiments.videoBackpressure))
        XCTAssertFalse(current.isOn(Experiments.cornerMasks))

        await controller.stopCasting()
        XCTAssertTrue(current.isOn(Experiments.videoBackpressure), "真正收场后新值立即进入盒子")
        XCTAssertTrue(current.isOn(Experiments.cornerMasks))

        // 收场之后再投：这才是新的一遍，声音留给手机。
        let made = carried.all.count
        await controller.cast(to: row)
        try await waitUntil("再投的那一遍造了内容源") { carried.all.count > made }
        XCTAssertEqual(carried.all.last, false)
        let next = await controller.snapshot
        XCTAssertEqual(next.session?.audio, .off(.leftToPhone))
        await controller.stopCasting()
    }
}
