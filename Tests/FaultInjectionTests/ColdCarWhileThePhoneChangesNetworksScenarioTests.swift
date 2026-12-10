import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import EasyConnSink
import Foundation
import Simulation
import XCTest

private let changingNetworks = SourceActivity(isReconnectingWiFi: true)
private let changedNetworks = SourceActivity(isReconnectingWiFi: false, hasReconnectedWiFi: true)

/// 包着脚本内容源的一层，像车载界面的源：启动之后画面才来（所以同一台车机第二次投时它先起）；用例可以让它答
/// 「这一遍一起来就要让手机换一次网」（`holdsSinkUntilWiFiReady`），并且一起来就报「正在重新连 Wi‑Fi」。
private final class NetworkChangingSource: ProjectionSource, @unchecked Sendable {
    let inner: ScriptedSource
    let id: SourceID
    let capabilities: SourceCapabilities
    private let lock = NSLock()
    private var holds = false
    private var saysAtStart: SourceActivity?
    private var endsBecause: ContentSourceEnding?
    private var door: AsyncStream<Void>.Continuation?
    private var doorStream: AsyncStream<Void>?
    private var atTheDoor = 0

    init(_ inner: ScriptedSource) {
        self.inner = inner
        id = inner.id
        let own = inner.capabilities
        capabilities = SourceCapabilities(
            codecs: own.codecs, maxWidth: own.maxWidth, maxHeight: own.maxHeight, maxFPS: own.maxFPS,
            providesAudio: own.providesAudio, firstPictureComesLater: true)
    }

    /// 用例指挥：之后的启动这样表现。
    /// - Parameter waitsAtTheDoor: `start` 一进门先停住（还什么都没报），等用例叫 `letStartProceed()`。真机上
    ///   内容源的启动和连车机是两个任务各走各的，谁先谁后说不准；停在门口就是「连车机的那一头先走到了」。
    /// - Parameter endsBecause: 被问到「为什么没出画面就结束了」时这样答。
    func plan(
        holdsSink: Bool, saysAtStart: SourceActivity?, waitsAtTheDoor: Bool = false,
        endsBecause: ContentSourceEnding? = nil
    ) {
        lock.withLock {
            holds = holdsSink
            self.saysAtStart = saysAtStart
            self.endsBecause = endsBecause
            if waitsAtTheDoor {
                let (stream, continuation) = AsyncStream<Void>.makeStream()
                (doorStream, door) = (stream, continuation)
            } else {
                (doorStream, door) = (nil, nil)
            }
        }
    }

    /// `start` 进了门、正停在那里等放行。
    var isWaitingAtTheDoor: Bool { lock.withLock { atTheDoor > 0 } }
    /// 用例指挥：停在门口的 `start` 接着往下走。
    func letStartProceed() { lock.withLock { door }?.finish() }

    var holdsSinkUntilWiFiReady: Bool { lock.withLock { holds } }

    func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
        if let waiting = lock.withLock({ doorStream }) {
            lock.withLock { atTheDoor += 1 }
            for await _ in waiting {}
            lock.withLock { atTheDoor -= 1 }
        }
        if let said = lock.withLock({ saysAtStart }) { inner.report(said) }
        return try await inner.start(prefer: prefer, env: env)
    }

    func endingBeforeFirstPicture() async -> ContentSourceEnding? { lock.withLock { endsBecause } }
    func inject(_ event: InputEvent) async { await inner.inject(event) }
    func stop() async { await inner.stop() }
    func reformat(to format: NegotiatedFormat) async -> Bool { await inner.reformat(to: format) }
    func observeActivity(_ onChange: @escaping @Sendable (SourceActivity) -> Void) {
        inner.observeActivity(onChange)
    }
}

/// 换了车 / 换了 Wi‑Fi 之后的头一次投，车机应用也是刚起来的（实车上有过）：
/// 真控制器 → 编排器 → 真的亿连宿（产品默认参数）→ 故障注入层 → 虚拟车机。车机照实车上较新的车机应用：头一条会话业务口
/// 握完手要多等 5 秒才来连控制口（`VirtualEasyConnCar.measuredFirstSessionMirrorDelay`）。内容源像车载界面的
/// 源：这台车机记着画面格式，所以它不等车机连上就先起；它一起来就要让手机换一次网，手机离开网络 3 秒。
///
/// 时间走虚拟时钟，每步 50 毫秒，内容源起着的时候每步出一帧画面；每一步都等各方手上的事做完再走下一步。
/// 真手机、实车上没跑过这个次序。
final class ColdCarWhileThePhoneChangesNetworksScenarioTests: XCTestCase {
    override func setUp() {
        super.setUp()
        QuietPoint.shared.install()
    }

    override func tearDown() {
        QuietPoint.shared.remove()
        super.tearDown()
    }

    private static let carAddress = "192.168.43.77"

    private final class Rig: @unchecked Sendable {
        let clock = VirtualClock()
        let faults: FaultInjectingFabric
        let directory = InMemoryServiceDirectory()
        let car: VirtualEasyConnCar
        let scripted = ScriptedSource()
        let source: NetworkChangingSource
        let sink = EasyConnReverseSink(audioCushion: nil)
        let notes = RecordingNotes()
        let controller: CastController

        /// - Parameter mirrorDelays: 车机的第几条会话在连控制口之前多等多久（见 `VirtualEasyConnCar.init`）。
        init(mirrorDelays: [TimeSpan]) {
            let wire = InMemoryFabric(clock: clock)
            faults = FaultInjectingFabric(wire, clock: clock, seed: 1)
            let address = ColdCarWhileThePhoneChangesNetworksScenarioTests.carAddress
            car = VirtualEasyConnCar(
                inviteEndpoint: TransportEndpoint(host: address, port: 10930),
                width: 1908, height: 672, pullCount: 1_000_000, enforceFirstFrameCheck: true,
                videoSilenceTimeout: VirtualEasyConnCar.measuredVideoSilenceTimeout,
                disconnectSettleTime: VirtualEasyConnCar.measuredDisconnectSettleTime,
                heartbeatInterval: VirtualEasyConnCar.measuredHeartbeatInterval,
                controlHeartbeatInterval: VirtualEasyConnCar.measuredControlHeartbeatInterval,
                mirrorDelays: mirrorDelays)
            car.start(
                env: RuntimeEnv(
                    clock: clock, random: DeterministicRandom(seed: 2), fabric: wire.host(address)))
            let source = NetworkChangingSource(scripted)
            self.source = source
            let runtime = RuntimeEnv(
                clock: clock, random: DeterministicRandom(seed: 1), fabric: faults, serviceBrowser: directory,
                notes: notes)
            controller = CastController(
                CastEnvironment(
                    runtime: runtime, sinks: [sink], sources: [SourceOption(id: source.id) { source }],
                    store: InMemoryKeyValueStore()))
        }

        var nowSeconds: Double { Double(clock.now().nanos) / 1e9 }

        /// 车机在网络上宣告自己（带着稳定的编号：有它才记得住这台车机的画面格式），等它出现在列表里。
        func discoverTheCar() async throws -> ReceiverRow {
            await controller.startDiscovery()
            directory.publish(
                ServiceInstance(
                    id: ServiceInstanceID(name: "EasyConn", type: ServiceType("_EasyConn._tcp")),
                    addresses: [ColdCarWhileThePhoneChangesNetworksScenarioTests.carAddress], port: 49850,
                    txt: ["ec_name": "演示车机", "port": "10930", "huid": "HU-0001"]))
            let controller = self.controller
            try await waitUntil("车机出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
            let rows = await controller.snapshot.receivers.rows
            return try XCTUnwrap(rows.first)
        }

        func phase() async -> SessionPhase? { await controller.snapshot.session?.phase }

        func isStreaming() async -> Bool {
            if case .streaming? = await phase() { return true }
            return false
        }

        func count(_ topic: String) -> Int { notes.notes(about: topic).count }

        private func fingerprint() async -> [Int] {
            let links = faults.summary()
            return [
                links.count, links.reduce(0) { $0 + $1.sends }, links.reduce(0) { $0 + $1.receives },
                clock.pendingCount, clock.fixturePendingCount, await car.mirror.invitesAnswered,
                await car.recorder.frames.count, notes.notes.count,
            ]
        }

        /// 各方手上的事都做完了。数不了任务片段的时候（不在 Linux 上）看几眼没变化就当做完了。
        func settle() async {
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

        /// 虚拟时间走一步：拨钟，内容源出一帧画面（它没起着的时候这一帧不作数），等各方做完。
        func step() async {
            clock.advance(by: .milliseconds(50))
            scripted.emitVideo()
            await settle()
        }

        func run(_ seconds: Double) async {
            for _ in 0..<Int((seconds / 0.05).rounded()) { await step() }
        }

        /// 走到虚拟时间的第 `seconds` 秒。
        func run(until seconds: Double) async {
            while nowSeconds < seconds - 1e-6 { await step() }
        }

        /// 一步一步走到出画面；`limit` 秒（虚拟时间）内没出就报错。
        func stepUntilStreaming(_ what: String, within limit: Double) async throws {
            let began = nowSeconds
            while !(await isStreaming()) {
                guard nowSeconds - began < limit else {
                    let (phase, failure) = (await self.phase(), await controller.snapshot.lastFailure)
                    throw WaitTimeout(
                        description: "\(what)：\(limit) 秒内没出画面；阶段 \(String(describing: phase))，"
                            + "失败 \(String(describing: failure))")
                }
                await step()
            }
        }

        /// 停止投屏，核对什么都没剩下。
        func finish(_ what: String) async {
            await controller.stopCasting()
            for link in faults.links() { await link.releasePeer() }
            let census = await faults.settledCensus()
            XCTAssertTrue(
                census.isQuiet, "\(what)：收尾后还剩 \(census)；\(faults.leftovers().joined(separator: "；"))")
        }
    }

    /// 先投成一次、停掉：这台车机记着画面格式了（车机的头一条会话在这里用掉，照 `mirrorDelays` 的第一项）。
    private func castOnceAndStop(_ rig: Rig, to row: ReceiverRow) async throws {
        await rig.controller.cast(to: row)
        try await rig.stepUntilStreaming("先投成一次", within: 3)
        await rig.run(0.5)
        await rig.controller.stopCasting()
        await rig.run(0.5)
        for link in rig.faults.links() { await link.releasePeer() }
        let invites = await rig.car.mirror.invitesAnswered
        XCTAssertEqual(invites, 1, "前提")
        XCTAssertEqual(rig.count("cast.source.early"), 0, "前提——头一次没有记着的格式，内容源不先起")
    }

    /// 内容源答得出「这一遍一起来就要换网」（第二层）：连车机等它换完再开始。换网的 4.5 秒里一次邀请都不发；
    /// 换完才发，车机握完业务口等它那 5 秒，来连控制口，出画面。车机那头从头到尾只有这一条会话——没有被掐断
    /// 过、没有第二次邀请；手机这头不报失败、不算重连、首连没有被收掉过。
    func testAColdCarIsInvitedOnlyAfterTheSourceHasChangedNetworksAndIsNeverCutOff() async throws {
        let rig = Rig(mirrorDelays: [.seconds(0), VirtualEasyConnCar.measuredFirstSessionMirrorDelay])
        let (controller, car, notes) = (rig.controller, rig.car, rig.notes)
        let row = try await rig.discoverTheCar()
        try await castOnceAndStop(rig, to: row)
        let picturesBefore = await car.recorder.videoCount()

        rig.source.plan(holdsSink: true, saysAtStart: changingNetworks, waitsAtTheDoor: true)
        let began = rig.nowSeconds
        await controller.cast(to: row)
        // 内容源的启动还停在门口、一个字都没报：接收端已经歇着了，没有去找车机。
        try await waitUntil("内容源先起了，停在门口；接收端歇着") {
            guard rig.source.isWaitingAtTheDoor, rig.count("cast.sink.prehold") == 1 else { return false }
            guard case .waitingForLink? = await rig.phase() else { return false }
            return true
        }
        await rig.run(0.2)
        var invites = await car.mirror.invitesAnswered
        XCTAssertEqual(invites, 1, "内容源还没报，手机已经不去找车机了")
        rig.source.letStartProceed()
        try await waitUntil("内容源起来了，说正在换网") {
            guard rig.scripted.startCount == 2 else { return false }
            return await controller.snapshot.session?.sourceActivity == changingNetworks
        }

        // 起步 1.5 秒手机离开网络，3 秒后连回来：这 4.5 秒里手机没有去找车机。
        await rig.run(until: began + 4.5)
        invites = await car.mirror.invitesAnswered
        XCTAssertEqual(invites, 1, "换网的工夫里一次邀请都没发")
        XCTAssertEqual(car.mirrorDelaysBegun, 0)
        var snapshot = await controller.snapshot
        XCTAssertNil(snapshot.lastEnding, "这一遍没有结束")
        XCTAssertNil(snapshot.lastFailure)

        // 换完了：这才邀请。车机握完业务口，等它那 5 秒。
        rig.scripted.report(changedNetworks)
        try await waitUntil("车机握完业务口，开始等了") { car.mirrorDelaysBegun == 1 }
        try await rig.stepUntilStreaming("换完网之后", within: 6)
        let took = rig.nowSeconds - began
        XCTAssertEqual(took, 9.5, accuracy: 0.15, "换网 4.5 秒 + 车机冷连 5 秒，连上就出画面")
        await rig.run(1.0)

        invites = await car.mirror.invitesAnswered
        XCTAssertEqual(invites, 2, "两次投屏各一次邀请：这一次只邀请了一回")
        XCTAssertEqual(car.mirrorDelaysBegun, 1, "车机那 5 秒只走了一遍")
        snapshot = await controller.snapshot
        let streaming = await rig.isStreaming()
        XCTAssertTrue(streaming, "还在出画面")
        XCTAssertNil(snapshot.lastFailure, "不报失败")
        XCTAssertEqual(snapshot.session?.reconnects, 0, "不算重连")
        XCTAssertEqual(rig.count("session.first_connect.held"), 0, "首连没有被收掉过")
        XCTAssertEqual(rig.count("session.interrupted"), 0)
        XCTAssertEqual(rig.count("easyconn.handshake.timeout"), 0)
        XCTAssertEqual(rig.count("sink.resume.timeout"), 0)
        XCTAssertEqual(notes.notes(about: "sink.resumed").last?["afterMs"], "4500")
        XCTAssertEqual(rig.scripted.startCount, 2, "内容源没有重起")
        XCTAssertEqual(notes.notes(about: "cast.source.attach").last?["outcome"], "joined")
        let pictures = await car.recorder.videoCount()
        XCTAssertGreaterThanOrEqual(pictures - picturesBefore, 15, "车机上出了画面")
        let rejected = await car.mirror.rejectedFrames
        XCTAssertEqual(rejected, 0, "没有帧被车机的首帧校验丢掉")
        await rig.finish("先换网再连")
    }

    /// 内容源事先答不出来（第一层）：两头同时起步，车机握完业务口正等它那 5 秒，第 1.5 秒内容源才说要换网，
    /// 手机离开网络 3 秒。握到一半的首连当场收掉（车机那头这条会话没了），换完再邀请一回，出画面。手机这头
    /// 不报失败、不算重连；车机那头被掐断过一回——这就是第二层要省掉的。
    func testAColdCarCutOffHalfwayThroughItsHandshakeIsInvitedAgainAndShowsThePicture() async throws {
        let rig = Rig(mirrorDelays: [.seconds(0), VirtualEasyConnCar.measuredFirstSessionMirrorDelay])
        let (controller, car, notes) = (rig.controller, rig.car, rig.notes)
        let row = try await rig.discoverTheCar()
        try await castOnceAndStop(rig, to: row)

        let began = rig.nowSeconds
        await controller.cast(to: row)
        try await waitUntil("内容源先起了；车机握完业务口，开始等了") {
            rig.scripted.startCount == 2 && car.mirrorDelaysBegun == 1
        }
        XCTAssertEqual(rig.count("cast.sink.prehold"), 0, "前提——内容源没说要换网，接收端没有先歇着")

        await rig.run(until: began + 1.5)
        rig.scripted.report(changingNetworks)
        try await waitUntil("握到一半的首连收掉了，在等") {
            guard rig.count("session.first_connect.held") == 1 else { return false }
            guard case .waitingForLink? = await rig.phase() else { return false }
            return true
        }
        XCTAssertEqual(notes.notes(about: "session.first_connect.held").first?["why"], "suspended")
        await rig.run(until: began + 4.5)
        var snapshot = await controller.snapshot
        XCTAssertNil(snapshot.lastEnding, "这一遍没有结束")
        XCTAssertNil(snapshot.lastFailure)

        rig.scripted.report(changedNetworks)
        try await rig.stepUntilStreaming("换完网之后", within: 8)
        await rig.run(1.0)
        let invites = await car.mirror.invitesAnswered
        XCTAssertEqual(invites, 3, "这一次邀请了两回：被收掉的那一回和连成的那一回")
        snapshot = await controller.snapshot
        let streaming = await rig.isStreaming()
        XCTAssertTrue(streaming, "还在出画面")
        XCTAssertNil(snapshot.lastFailure, "不报失败")
        XCTAssertEqual(snapshot.session?.reconnects, 0, "不算重连")
        XCTAssertEqual(rig.count("session.interrupted"), 0)
        XCTAssertEqual(rig.scripted.startCount, 2, "内容源没有重起")
        let rejected = await car.mirror.rejectedFrames
        XCTAssertEqual(rejected, 0, "没有帧被车机的首帧校验丢掉")
        await rig.finish("握到一半换网")
    }

    /// 车机热点名称填错了：内容源一起来就让手机换网，手机被带到了别的网络上，
    /// 3 秒后内容源看出来、以「名称对不上」收场。这一次投屏在那一刻就结束、报的就是「名称对不上」；车机一回都
    /// 没被邀请（它还冷着，连上要 5 秒，连上了也只是为了告别）；内容源只起了这一回——没有新起一个再试、再把
    /// 手机踢下网一次。
    func testAWrongWiFiNameIsReportedAtOnceWithoutInvitingTheCarOrTryingASecondTime() async throws {
        let rig = Rig(mirrorDelays: [.seconds(0), VirtualEasyConnCar.measuredFirstSessionMirrorDelay])
        let (controller, car) = (rig.controller, rig.car)
        let row = try await rig.discoverTheCar()
        try await castOnceAndStop(rig, to: row)

        rig.source.plan(holdsSink: true, saysAtStart: changingNetworks, endsBecause: .wifiNameMismatch)
        let began = rig.nowSeconds
        await controller.cast(to: row)
        try await waitUntil("内容源先起了，说正在换网；接收端歇着") {
            guard rig.scripted.startCount == 2, rig.count("cast.sink.prehold") == 1 else { return false }
            guard case .waitingForLink? = await rig.phase() else { return false }
            return true
        }

        await rig.run(until: began + 3.0)
        rig.scripted.finishStream()
        try await waitUntil("这一次投屏结束了，报的是名称对不上") {
            let snapshot = await controller.snapshot
            return snapshot.session == nil && snapshot.lastFailure?.reason == .wifiNameMismatch
        }
        XCTAssertEqual(rig.nowSeconds - began, 3.0, accuracy: 0.001, "内容源看出来的那一刻就报，没有再等")

        // 之后的 8 秒里什么都不再发生：不邀请车机，不再起内容源，也不自动再投。
        await rig.run(8.0)
        let invites = await car.mirror.invitesAnswered
        XCTAssertEqual(invites, 1, "这一次车机一回都没被邀请")
        XCTAssertEqual(car.mirrorDelaysBegun, 0)
        XCTAssertEqual(rig.scripted.startCount, 2, "内容源只起了这一回：手机只被带离网络一次")
        XCTAssertEqual(rig.count("cast.start"), 2, "没有自动再投")
        XCTAssertEqual(rig.notes.notes(about: "cast.end").last?["reason"], "wifiNameMismatch")
        await rig.finish("名称填错")
    }
}
