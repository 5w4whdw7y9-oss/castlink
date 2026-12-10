import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CastLinkAppCore

/// 新的连接流程里「热点名称和密码」这件事怎么办（`HotspotFlow`）：
///
/// - 甲、这台车机名下存着真的 → 照平常。
/// - 乙 1、没存着、手机已经在它的网段上 → 不带凭据试着请手机来连一次；请手机来连的那一句发出去起 3 秒里手机
///   连进来了就照平常往下投。
/// - 乙 2、3 秒里没连进来，或者手机本来就不在它的网段上 → 经蓝牙向车机要。用户点的那一次都要；自动连上的
///   那一次只在试投没连进来时要（局域网那一路没投成，换到蓝牙），手机不在它的网段上时不去要。
///
/// 接收端是卡得住的那一个（连接停在半路，钟上没有别人的闹钟）；它在发现里报的那一台有网络地址，好看手机和它
/// 在不在一个网段上。
final class CastControllerHotspotProbeTests: XCTestCase {
    private static let car = DiscoveredPeer(
        id: "192.168.43.1:10930", name: "车机", sinkID: HeldSink.sinkID, identity: "HU-CAR")
    private static let onTheCarsNetwork = LocalAddress(
        interfaceName: "en0", address: "192.168.43.65", prefixLength: 24)
    private static let atHome = LocalAddress(interfaceName: "en0", address: "192.168.1.23", prefixLength: 24)

    /// 用例说了算的那几样：名下存没存着、这条路归不归新流程管；控制器问过什么、叫没叫「经蓝牙向车机要」记着。
    private final class Script: @unchecked Sendable {
        private let lock = NSLock()
        private var saved: Bool? = false
        private var applying = true
        private var made: [SourceRequest] = []
        private var asked = 0
        private var waited = 0
        private var happened: [String] = []
        private let (endings, ending) = AsyncStream<BluetoothCarAskOutcome>.makeStream()

        func setSaved(_ value: Bool?) { lock.withLock { saved = value } }
        func setApplies(_ value: Bool) { lock.withLock { applying = value } }
        var hasSaved: Bool? { lock.withLock { saved } }
        var applies: Bool { lock.withLock { applying } }
        var requests: [SourceRequest] { lock.withLock { made } }
        var asks: Int { lock.withLock { asked } }
        /// 控制器按先后说的那两样：「开投了」（`CastEnvironment.castBegan`）、「经蓝牙向车机要」。
        var events: [String] { lock.withLock { happened } }
        func add(_ request: SourceRequest) { lock.withLock { made.append(request) } }
        func askCar() {
            lock.withLock {
                asked += 1
                happened.append("ask_car")
            }
        }
        func castBegan() { lock.withLock { happened.append("cast_began") } }
        func stopAsking() { lock.withLock { happened.append("stop_asking") } }

        /// 控制器自己去叫的那一个口子（`HotspotFlow.askCarAndWait`）被叫了几回。
        var waitingAsks: Int { lock.withLock { waited } }

        /// 那一个口子：记一笔，停着，等用例说这一回怎么收的场（`askEnds`）。
        func askCarAndWait() async -> BluetoothCarAskOutcome {
            lock.withLock {
                waited += 1
                happened.append("ask_car_and_wait")
            }
            for await outcome in endings { return outcome }
            return .calledOff
        }

        /// 蓝牙那一头这一回收场了。
        func askEnds(_ outcome: BluetoothCarAskOutcome) { ending.yield(outcome) }
    }

    /// 界面订着的那条快照流上最近到的一份（发出去的，不是控制器手里的）。
    private final class Published: @unchecked Sendable {
        private let lock = NSLock()
        private var last: CastSnapshot?
        private var task: Task<Void, Never>?

        init(_ snapshots: AsyncStream<CastSnapshot>) {
            task = Task { [weak self] in
                for await snapshot in snapshots { self?.lock.withLock { self?.last = snapshot } }
            }
        }

        var latest: CastSnapshot? { lock.withLock { last } }
        func cancel() { task?.cancel() }
    }

    private struct Rig {
        let world: World
        let sink = HeldSink(announcing: CastControllerHotspotProbeTests.car)
        let script = Script()
        let addresses: VirtualLocalAddresses
        let controller: CastController

        /// - Parameters:
        ///   - reformats: 内容源能不能在投屏中途换画面格式；不能的，接收端换了格式控制器就停了重来。
        ///   - waits: 连「等它收了场才回来」的那个口子也接上（`HotspotFlow.askCarAndWait`，控制器自己去叫的那一种）。
        init(
            phone: LocalAddress = CastControllerHotspotProbeTests.onTheCarsNetwork, asksCar: Bool = true,
            reformats: Bool = true, waits: Bool = false
        ) {
            world = World(reformats: reformats, picturesLater: true)
            addresses = VirtualLocalAddresses([phone])
            let (captures, script) = (world.captures, script)
            var environment = CastEnvironment(
                runtime: world.runtime, sinks: [sink],
                sources: [
                    SourceOption(
                        id: TestScreenSource.sourceID,
                        makeFor: { request in
                            script.add(request)
                            return captures.makeSource()
                        })
                ],
                store: world.store, localAddresses: addresses)
            var askCar: (@Sendable () async -> Void)?
            if asksCar { askCar = { script.askCar() } }
            var askCarAndWait: (@Sendable () async -> BluetoothCarAskOutcome)?
            if waits { askCarAndWait = { await script.askCarAndWait() } }
            environment.allowsBluetoothCast = true
            environment.hotspotFlow = HotspotFlow(
                applies: { _ in script.applies }, hasSavedHotspot: { _ in script.hasSaved }, askCar: askCar,
                stopAsking: { script.stopAsking() }, askCarAndWait: askCarAndWait)
            environment.castBegan = { script.castBegan() }
            controller = CastController(environment)
        }

        var probes: [String] {
            world.notes.notes(about: "cast.probe").map { note in
                note.fields.filter { $0.name != "n" }.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
            }
        }

        /// 控制器自己经蓝牙向车机要的那几笔（`cast.auto.ask`）。
        var autoAsks: [String] {
            world.notes.notes(about: "cast.auto.ask").map { note in
                note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
            }
        }

        /// 「隔一会儿自动再试」的那几笔（`cast.retry`）。
        var retries: [String] {
            world.notes.notes(about: "cast.retry").map { note in
                note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
            }
        }

        var starts: [String?] { world.notes.notes(about: "cast.start").map { $0["by"] } }

        /// 找到车机，点它，停在「正在连」（接收端那一头卡着）。
        func tapTheCar() async throws {
            await controller.startDiscovery()
            try await waitUntil("车机出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
            sink.holdConnects()
            await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
        }

        func source() throws -> TestScreenSource { try XCTUnwrap(world.captures.latestSource) }
    }

    // MARK: 乙 1

    /// 名下没存着、手机在车机的网段上：这一次不带凭据试投。请手机来连的那一句发出去起掐 3 秒；差 1 毫秒到点时
    /// 手机连进来了——成了，照平常往下走，再过多久都不收它，也不找蓝牙。
    func testWithNothingSavedOnTheCarsNetworkTheCastProbesAndGoesOnOnceThePhoneConnects() async throws {
        XCTAssertEqual(CastController.probeLimit, .seconds(3))
        let rig = Rig()
        try await rig.tapTheCar()
        try await waitUntil("正在连，卡在接收端那一头") { rig.sink.connectsBegun == 1 }
        XCTAssertEqual(rig.script.requests.map(\.probesWithoutCredentials), [true], "内容源被告知：这一次是试投")
        XCTAssertEqual(rig.probes, [], "那一句还没发出去：不掐表")

        // 内容源先报了别的（那一句还没发出去）：还是不掐表，过多久这一次都在。
        let source = try rig.source()
        source.report(SourceActivity(isReconnectingWiFi: true))
        try await waitUntil("控制器收到了") {
            await rig.controller.snapshot.session?.sourceActivity.isReconnectingWiFi == true
        }
        rig.world.clock.advance(by: .seconds(10))
        for _ in 0..<200 { await Task.yield() }
        let waiting = await rig.controller.snapshot
        XCTAssertNotNil(waiting.session, "表从那一句发出去才走")
        XCTAssertEqual(rig.probes, [])

        let mark = rig.world.clock.scheduledCount
        source.report(SourceActivity(hasAskedPhone: true))
        try await waitUntil("发出去了：开始掐表") { rig.probes == ["state=asked limitMs=3000"] }
        let armed = await rig.world.clock.newTimer(since: mark, lasting: CastController.probeLimit)
        XCTAssertTrue(armed)
        rig.world.clock.advance(by: .milliseconds(2_999))
        source.report(SourceActivity(phoneHasConnected: true, hasAskedPhone: true))
        try await waitUntil("手机连进来了") {
            rig.probes == ["state=asked limitMs=3000", "state=connected afterMs=2999"]
        }
        rig.world.clock.advance(by: .seconds(10))
        for _ in 0..<200 { await Task.yield() }
        let snapshot = await rig.controller.snapshot
        XCTAssertNotNil(snapshot.session, "这一次照常往下走")
        XCTAssertEqual(rig.script.asks, 0, "不找蓝牙")
        XCTAssertEqual(rig.probes.count, 2)
        await rig.controller.stopCasting()
    }

    // MARK: 乙 2

    /// 3 秒里手机没连进来：这一次以「手机没有来连」收场，接着经蓝牙向车机要热点（用户点的那一次）。
    func testAProbeThePhoneDoesNotAnswerInThreeSecondsEndsAndTheCarIsAskedOverBluetooth() async throws {
        let rig = Rig()
        try await rig.tapTheCar()
        try await waitUntil("正在连，卡在接收端那一头") { rig.sink.connectsBegun == 1 }
        let source = try rig.source()
        source.report(SourceActivity(hasAskedPhone: true))
        try await waitUntil("发出去了：开始掐表") { rig.probes == ["state=asked limitMs=3000"] }
        // 那一句重发了、内容源又报了别的：不重新掐。
        rig.world.clock.advance(by: .seconds(1))
        source.report(SourceActivity(isRecallingPhone: true, hasAskedPhone: true))
        try await waitUntil("控制器收到了") {
            await rig.controller.snapshot.session?.sourceActivity.isRecallingPhone == true
        }
        rig.world.clock.advance(by: .milliseconds(1_999))
        for _ in 0..<200 { await Task.yield() }
        let still = await rig.controller.snapshot
        XCTAssertNotNil(still.session, "差 1 毫秒到 3 秒：还在等")
        XCTAssertEqual(rig.script.asks, 0)

        rig.world.clock.advance(by: .milliseconds(1))
        try await waitUntil("到点：收掉这一次，经蓝牙向车机要") { rig.script.asks == 1 }
        XCTAssertEqual(rig.probes, ["state=asked limitMs=3000", "state=timed_out afterMs=3000 next=ask_car"])
        // 「开投了，蓝牙让开」是控制器在开投的那一下说的，排在「向车机要」前头，之后不再说——蓝牙那一头刚起的
        // 连接不会被这一次试投留下的一声停掉。
        for _ in 0..<200 { await Task.yield() }
        XCTAssertEqual(rig.script.events, ["cast_began", "ask_car"])
        let snapshot = await rig.controller.snapshot
        XCTAssertNil(snapshot.session)
        XCTAssertEqual(snapshot.lastFailure?.reason, .phoneDidNotConnect)
        XCTAssertEqual(snapshot.failedPeer?.id, Self.car.id)
        rig.sink.releaseConnects()
    }

    /// 没接蓝牙的组合根：到点照样收掉这一次（界面那一头叫人填），记录里说没有下一步。
    func testWithoutBluetoothATimedOutProbeJustEnds() async throws {
        let rig = Rig(asksCar: false)
        try await rig.tapTheCar()
        try await waitUntil("正在连，卡在接收端那一头") { rig.sink.connectsBegun == 1 }
        try rig.source().report(SourceActivity(hasAskedPhone: true))
        try await waitUntil("发出去了：开始掐表") { rig.probes == ["state=asked limitMs=3000"] }
        rig.world.clock.advance(by: .seconds(3))
        try await waitUntil("到点：这一次收场") { await rig.controller.snapshot.session == nil }
        XCTAssertEqual(rig.probes.last, "state=timed_out afterMs=3000 next=none")
        let reason = await rig.controller.snapshot.lastFailure?.reason
        XCTAssertEqual(reason, .phoneDidNotConnect)
        rig.sink.releaseConnects()
    }

    /// 用户在掐表的那 3 秒里点了停止：这一次就是停了，闹钟撤掉，到点什么都不发生、不找蓝牙。
    func testStoppingDuringTheProbeCancelsItAndNothingIsAskedOfTheCar() async throws {
        let rig = Rig()
        try await rig.tapTheCar()
        try await waitUntil("正在连，卡在接收端那一头") { rig.sink.connectsBegun == 1 }
        try rig.source().report(SourceActivity(hasAskedPhone: true))
        try await waitUntil("发出去了：开始掐表") { rig.probes == ["state=asked limitMs=3000"] }
        rig.sink.releaseConnects()
        await rig.controller.stopCasting()
        rig.world.clock.advance(by: .seconds(10))
        for _ in 0..<200 { await Task.yield() }
        XCTAssertEqual(rig.probes, ["state=asked limitMs=3000"])
        XCTAssertEqual(rig.script.asks, 0)
        let snapshot = await rig.controller.snapshot
        XCTAssertNil(snapshot.lastFailure, "用户停的，不是没成")
    }

    /// 名下没存着、手机不在车机的网段上：不带凭据请不来——不开投，直接经蓝牙向车机要。没接蓝牙的照老样子开投。
    func testOffTheCarsNetworkWithNothingSavedTheCarIsAskedOverBluetoothAtOnce() async throws {
        let rig = Rig(phone: Self.atHome)
        try await rig.tapTheCar()
        try await waitUntil("经蓝牙向车机要") { rig.script.asks == 1 }
        XCTAssertEqual(rig.probes, ["state=skipped why=not_on_network next=ask_car"])
        XCTAssertEqual(rig.script.requests.count, 0, "没有造内容源：没开投")
        XCTAssertEqual(rig.sink.connectsBegun, 0)
        let snapshot = await rig.controller.snapshot
        XCTAssertNil(snapshot.session)

        let plain = Rig(phone: Self.atHome, asksCar: false)
        try await plain.tapTheCar()
        try await waitUntil("照老样子开投") { plain.sink.connectsBegun == 1 }
        XCTAssertEqual(plain.script.requests.map(\.probesWithoutCredentials), [false])
        XCTAssertEqual(plain.probes, [])
        plain.sink.releaseConnects()
        await plain.controller.stopCasting()
    }

    // MARK: 甲，和不归新流程管的

    /// 名下存着真的、钥匙串这一刻读不出来（不知道存没存）、这条路不归新流程管（别的内容源、手机没连 Wi‑Fi）：
    /// 都照平常开投——请求里不说试投，内容源说那一句发出去了也不掐表。
    func testASavedHotspotAnUnreadableOneAndOtherSourcesAreCastAsUsual() async throws {
        for (what, arrange) in [
            ("名下存着真的", { (script: Script) in script.setSaved(true) }),
            ("读不出来", { (script: Script) in script.setSaved(nil) }),
            ("不归新流程管", { (script: Script) in script.setApplies(false) }),
        ] {
            let rig = Rig()
            arrange(rig.script)
            try await rig.tapTheCar()
            try await waitUntil("\(what)：正在连") { rig.sink.connectsBegun == 1 }
            XCTAssertEqual(rig.script.requests.map(\.probesWithoutCredentials), [false], what)
            try rig.source().report(SourceActivity(hasAskedPhone: true))
            try await waitUntil("\(what)：控制器收到了") {
                await rig.controller.snapshot.session?.sourceActivity.hasAskedPhone == true
            }
            rig.world.clock.advance(by: .seconds(10))
            for _ in 0..<200 { await Task.yield() }
            let snapshot = await rig.controller.snapshot
            XCTAssertNotNil(snapshot.session, "\(what)：不掐表，这一次还在")
            XCTAssertEqual(rig.probes, [], what)
            XCTAssertEqual(rig.script.asks, 0, what)
            rig.sink.releaseConnects()
            await rig.controller.stopCasting()
        }
    }

    // MARK: 自动连上的那一次

    /// 上次用的车机再出现、自动连上的那一次也试投（手机在它的网段上、名下没存着）。试投没等来手机：**不等用户点，
    /// 接着经蓝牙向车机要**——局域网这一路没投成，换到蓝牙那一路。走的是「等它收了场才回来」的那个口子，不是
    /// 用户点的那一个。要着的时候快照里说正经蓝牙向车机要；那一头没要到，这一段收起来，留下的还是没成的那一次。
    func testAnAutoConnectedProbeThatTimesOutGoesOnToAskTheCarOverBluetooth() async throws {
        let rig = Rig(waits: true)
        let published = Published(rig.controller.snapshots)
        defer { published.cancel() }
        try await autoConnectedProbe(rig)
        XCTAssertEqual(rig.script.requests.map(\.probesWithoutCredentials), [false, true])
        XCTAssertEqual(rig.starts, ["user", "auto"])

        try rig.source().report(SourceActivity(hasAskedPhone: true))
        try await waitUntil("发出去了：开始掐表") { rig.probes == ["state=asked limitMs=3000"] }
        rig.world.clock.advance(by: .milliseconds(2_999))
        for _ in 0..<200 { await Task.yield() }
        XCTAssertEqual(rig.script.waitingAsks, 0, "差 1 毫秒到 3 秒：还在等")
        rig.world.clock.advance(by: .milliseconds(1))
        try await waitUntil("到点：这一次收场，经蓝牙向车机要") { rig.script.waitingAsks == 1 }
        XCTAssertEqual(rig.probes.last, "state=timed_out afterMs=3000 next=ask_car")
        XCTAssertEqual(rig.script.asks, 0, "用户点的那个口子没被叫")
        // 「开投了，蓝牙让开」排在「向车机要」前头，和用户点的那一次一个先后。
        XCTAssertEqual(rig.script.events.suffix(2), ["cast_began", "ask_car_and_wait"])
        var snapshot = await rig.controller.snapshot
        XCTAssertNil(snapshot.session)
        XCTAssertEqual(snapshot.lastFailure?.reason, .phoneDidNotConnect)
        XCTAssertEqual(
            snapshot.autoRetry,
            AutoRetry(peer: Self.car, step: .askingCarOverBluetooth, retriesDone: 0, limit: 3))
        XCTAssertEqual(rig.autoAsks, ["state=started after=2"])
        try await waitUntil("界面也看得到：正经蓝牙向车机要") {
            published.latest?.autoRetry?.step == .askingCarOverBluetooth
        }

        rig.script.askEnds(.failed(.carNotHeard))
        try await waitUntil("那一头没要到：这一段收起来") { await rig.controller.snapshot.autoRetry == nil }
        try await waitUntil("界面也看得到：收起来了") {
            published.latest.map { $0.autoRetry == nil && $0.lastFailure != nil } == true
        }
        snapshot = await rig.controller.snapshot
        XCTAssertEqual(snapshot.lastFailure?.reason, .phoneDidNotConnect, "留下的还是没成的那一次")
        XCTAssertEqual(
            rig.autoAsks,
            ["state=started after=2", "state=ended outcome=failed reason=carNotHeard afterMs=0"])
        rig.sink.releaseConnects()
    }

    /// 组合根没接「等它收了场才回来」的那个口子：自动连上的那一次照旧到点为止，不找蓝牙——用户点的那个口子
    /// 不拿来顶（它叫完就回来，控制器不知道那一回办完了没有）。
    func testWithoutTheWaitingAskAnAutoConnectedProbeJustEnds() async throws {
        let rig = Rig()
        try await autoConnectedProbe(rig)
        try rig.source().report(SourceActivity(hasAskedPhone: true))
        try await waitUntil("发出去了：开始掐表") { rig.probes == ["state=asked limitMs=3000"] }
        rig.world.clock.advance(by: .seconds(3))
        try await waitUntil("到点：这一次收场") { await rig.controller.snapshot.session == nil }
        for _ in 0..<200 { await Task.yield() }
        XCTAssertEqual(rig.probes.last, "state=timed_out afterMs=3000 next=none")
        XCTAssertEqual([rig.script.asks, rig.script.waitingAsks], [0, 0])
        let snapshot = await rig.controller.snapshot
        XCTAssertNil(snapshot.autoRetry)
        XCTAssertEqual(rig.autoAsks, [])
        rig.sink.releaseConnects()
    }

    /// 试投到点之后去不去要、走谁的口子，一张表。App 退到了后台、用户这期间又点了别的一台（排着队等这一次
    /// 收尾），哪一种都不找蓝牙；用户点的那一次走他的口子；自动连上的那一次只对上次用的那一台自己去要。
    /// 「又点了别的一台」只在这里钉：点另一台时占位和收掉这一次是控制器同一步里做完的，到点那一下撞上它的
    /// 窗口用例卡不住。
    func testWhatFollowsAProbeThatTimedOut() {
        func next(
            asksCar: Bool = true, background: Bool = false, movedOn: Bool = false, byUser: Bool,
            lastUsed: Bool = true
        ) -> CastController.AfterTheProbe {
            CastController.afterTheProbeTimedOut(
                asksCar: asksCar, inBackground: background, userMovedOn: movedOn, startedByUser: byUser,
                isLastUsed: lastUsed)
        }
        XCTAssertEqual(next(byUser: true), .theUsersAsk)
        XCTAssertEqual(next(byUser: true, lastUsed: false), .theUsersAsk, "用户点的：是不是上次用的都去")
        XCTAssertEqual(next(byUser: false), .theAutomaticAsk)
        XCTAssertEqual(next(byUser: false, lastUsed: false), .nothing, "自动的只对上次用的那一台")
        for byUser in [true, false] {
            XCTAssertEqual(next(asksCar: false, byUser: byUser), .nothing, "这一次本来就不去要")
            XCTAssertEqual(next(background: true, byUser: byUser), .nothing, "在后台")
            XCTAssertEqual(next(movedOn: true, byUser: byUser), .nothing, "又点了别的一台")
        }
    }

    /// 自动去要只对上次用的那一台。正连着 / 正试投着这一台时不给删除；
    /// App 退到了后台时到点也不去碰它的蓝牙（和用户点的那一次同一条规矩；又点了别的一台的那一种见上面那张表）。
    func testTheAutomaticAskIsOnlyForTheLastUsedCarInFrontAndNotWhenTheUserMovedOn() async throws {
        // 正连着 / 正试投着这台车机时不给删（返回 false）。
        let busy = Rig(waits: true)
        try await autoConnectedProbe(busy)
        try busy.source().report(SourceActivity(hasAskedPhone: true))
        try await waitUntil("发出去了：开始掐表") { busy.probes == ["state=asked limitMs=3000"] }
        let busyKey = ReceiverInterfaceSize.key(for: Self.car)
        let deletedWhileBusy = await busy.controller.deleteCar(receiverKey: busyKey)
        XCTAssertFalse(deletedWhileBusy, "正连着 / 正投着这一台时不给删")
        await busy.controller.stopCasting()
        busy.sink.releaseConnects()

        // 退到了后台。
        let away = Rig(waits: true)
        try await autoConnectedProbe(away)
        try away.source().report(SourceActivity(hasAskedPhone: true))
        try await waitUntil("发出去了：开始掐表") { away.probes == ["state=asked limitMs=3000"] }
        await away.controller.applicationDidEnterBackground()
        away.world.clock.advance(by: .seconds(3))
        try await waitUntil("到点：这一次收场") { await away.controller.snapshot.session == nil }
        for _ in 0..<200 { await Task.yield() }
        XCTAssertEqual(away.probes.last, "state=timed_out afterMs=3000 next=none")
        XCTAssertEqual(away.script.waitingAsks, 0, "在后台：不起蓝牙")
        away.sink.releaseConnects()
    }

    /// 控制器自己去要的那一回办着的时候，用户点了「停止」：那一头被叫停（`HotspotFlow.stopAsking`），快照里那一段
    /// 当场收起来；那一头随后答「被收了」，什么都不变。
    func testStoppingWhileTheCarIsAskedAutomaticallyCallsItOff() async throws {
        let rig = Rig(waits: true)
        let published = Published(rig.controller.snapshots)
        defer { published.cancel() }
        try await autoConnectedProbe(rig)
        try rig.source().report(SourceActivity(hasAskedPhone: true))
        try await waitUntil("发出去了：开始掐表") { rig.probes == ["state=asked limitMs=3000"] }
        rig.world.clock.advance(by: .seconds(3))
        try await waitUntil("到点：经蓝牙向车机要") { rig.script.waitingAsks == 1 }
        let asking = await rig.controller.snapshot
        XCTAssertEqual(asking.autoRetry?.step, .askingCarOverBluetooth)

        await rig.controller.stopCasting()
        XCTAssertEqual(rig.script.events.last, "stop_asking")
        var snapshot = await rig.controller.snapshot
        XCTAssertNil(snapshot.autoRetry, "点了停止：这一段当场收起来")
        try await waitUntil("界面也看得到：收起来了") { published.latest.map { $0.autoRetry == nil } == true }
        rig.script.askEnds(.calledOff)
        try await waitUntil("那一头答了") { rig.autoAsks.count == 2 }
        XCTAssertEqual(rig.autoAsks.last, "state=ended outcome=calledOff afterMs=0")
        snapshot = await rig.controller.snapshot
        XCTAssertNil(snapshot.autoRetry)
        XCTAssertNil(snapshot.session)
        rig.sink.releaseConnects()
    }

    /// 控制器自己去要、车机给了热点，蓝牙那一头回来开投：这一次**照自动的算**（记录里 `by=auto`）——没有人点过。
    /// 用户点的那一次（试投到点、经用户的那个口子去要）回来开投的照旧是 `by=user`；控制器自己去要着的时候用户
    /// 点了停止、之后蓝牙那一头才回来开投的，也算用户的（他自己又去点了蓝牙那一组）。
    func testACastThatComesBackFromAnAutomaticAskCountsAsAutomatic() async throws {
        let wifi = CarWiFiCredentials(networkName: "Car-AP", password: "car-pass-12")
        let rig = Rig(waits: true)
        try await autoConnectedProbe(rig)
        try rig.source().report(SourceActivity(hasAskedPhone: true))
        try await waitUntil("发出去了：开始掐表") { rig.probes == ["state=asked limitMs=3000"] }
        rig.world.clock.advance(by: .seconds(3))
        try await waitUntil("到点：经蓝牙向车机要") { rig.script.waitingAsks == 1 }
        rig.sink.releaseConnects()
        let taken = await rig.controller.castToCarHeardOverBluetooth(
            named: "车机", wifi: wifi, via: HeldSink.sinkID)
        XCTAssertEqual(taken, .taken)
        XCTAssertEqual(rig.starts, ["user", "auto", "auto"], "蓝牙那一头回来开投的这一次：自动的")
        var snapshot = await rig.controller.snapshot
        XCTAssertNil(snapshot.autoRetry, "有一次投屏了：那一段收起来")
        XCTAssertNotNil(snapshot.session)
        rig.script.askEnds(.handed)
        try await waitUntil("那一头答了") { rig.autoAsks.count == 2 }
        XCTAssertEqual(rig.autoAsks.last, "state=ended outcome=handed afterMs=0")
        await rig.controller.stopCasting()

        // 用户点的那一次。
        let tapped = Rig(waits: true)
        try await tapped.tapTheCar()
        try await waitUntil("正在连") { tapped.sink.connectsBegun == 1 }
        try tapped.source().report(SourceActivity(hasAskedPhone: true))
        try await waitUntil("发出去了：开始掐表") { tapped.probes == ["state=asked limitMs=3000"] }
        tapped.world.clock.advance(by: .seconds(3))
        try await waitUntil("到点：经蓝牙向车机要") { tapped.script.asks == 1 }
        XCTAssertEqual(tapped.script.waitingAsks, 0, "用户点的那一次走的是原来那个口子")
        snapshot = await tapped.controller.snapshot
        XCTAssertNil(snapshot.autoRetry, "用户点的：不是控制器自己接着办的那一段")
        tapped.sink.releaseConnects()
        _ = await tapped.controller.castToCarHeardOverBluetooth(named: "车机", wifi: wifi, via: HeldSink.sinkID)
        XCTAssertEqual(tapped.starts, ["user", "user"])
        await tapped.controller.stopCasting()

        // 控制器自己去要着的时候用户点了停止，之后蓝牙那一头才回来开投。
        let stopped = Rig(waits: true)
        try await askedAutomatically(stopped)
        stopped.sink.releaseConnects()
        await stopped.controller.stopCasting()
        _ = await stopped.controller.castToCarHeardOverBluetooth(
            named: "车机", wifi: wifi, via: HeldSink.sinkID)
        XCTAssertEqual(stopped.starts, ["user", "auto", "user"])
        await stopped.controller.stopCasting()
    }

    /// 自动连上、试投到点、控制器自己去经蓝牙向车机要了（那一头还没答）。
    private func askedAutomatically(_ rig: Rig) async throws {
        try await autoConnectedProbe(rig)
        try rig.source().report(SourceActivity(hasAskedPhone: true))
        try await waitUntil("发出去了：开始掐表") { rig.probes == ["state=asked limitMs=3000"] }
        rig.world.clock.advance(by: .seconds(3))
        try await waitUntil("到点：经蓝牙向车机要") { rig.script.waitingAsks == 1 }
    }

    /// 控制器自己去要着的那十几秒里，用户在设置里把「上次用的」忘掉了：照「用户动了手」收——那一头被叫停，
    /// 快照里那一段当场收起来，这一轮作废。不然蓝牙带着热点回来，刚忘掉的车没有人点就被连上。
    func testForgettingTheLastUsedCarWhileItIsAskedAutomaticallyCallsItOff() async throws {
        let rig = Rig(waits: true)
        try await askedAutomatically(rig)
        let stops = { (rig: Rig) in rig.script.events.filter { $0 == "stop_asking" }.count }
        let before = stops(rig)
        let key = ReceiverInterfaceSize.key(for: Self.car)
        let deleted = await rig.controller.deleteCar(receiverKey: key)
        XCTAssertTrue(deleted)
        XCTAssertEqual(stops(rig), before + 1, "那一头被叫停")
        XCTAssertEqual(rig.script.events.last, "stop_asking")
        let snapshot = await rig.controller.snapshot
        XCTAssertNil(snapshot.autoRetry, "那一段当场收起来")
        XCTAssertNil(snapshot.lastReceiver)
        XCTAssertEqual(rig.retries, ["state=cancelled why=deleted tried=0"])
        rig.script.askEnds(.calledOff)
        try await waitUntil("那一头答了") { rig.autoAsks.count == 2 }
        XCTAssertEqual(rig.retries, ["state=cancelled why=deleted tried=0"], "被收了的回话不再动什么")

        // 没在办的时候删除：不去叫停谁。
        let idle = Rig(waits: true)
        try await autoConnectedProbe(idle)
        await idle.controller.stopCasting()
        let idleBefore = stops(idle)
        let idleDeleted = await idle.controller.deleteCar(receiverKey: key)
        XCTAssertTrue(idleDeleted)
        XCTAssertEqual(stops(idle), idleBefore, "没有哪一头在办：不叫停谁")
        rig.sink.releaseConnects()
        idle.sink.releaseConnects()
    }

    /// 那一头说「交给了投屏」，可没有起来一次投屏：和没要到一样——这一段收起来，自动再试的那一轮到此为止
    /// （不然那一轮一直挂在「正经蓝牙要」上，没有人再往下办）。
    func testAnAutomaticAskThatSaysItHandedOverWithoutACastEndsTheRound() async throws {
        let rig = Rig(waits: true)
        try await askedAutomatically(rig)
        XCTAssertEqual(rig.retries, [], "前提：那一轮在办着，还没有哪一笔")
        rig.script.askEnds(.handed)
        try await waitUntil("那一头答了：这一段收起来") { await rig.controller.snapshot.autoRetry == nil }
        XCTAssertEqual(rig.retries, ["state=gave_up why=bluetooth_not_started tried=0"])
        let snapshot = await rig.controller.snapshot
        XCTAssertNil(snapshot.session)
        XCTAssertEqual(snapshot.lastFailure?.reason, .phoneDidNotConnect, "留下的还是没成的那一次")
        rig.sink.releaseConnects()
    }

    /// 上次用的那一台，**用户自己点的**那一次试投到点：走的还是用户的那个口子（叫完就回来），不是控制器自己接着
    /// 办的那一个——快照里没有「App 正自己接着办」那一段。
    func testATapOnTheLastUsedCarStillAsksThroughTheUsersOwnWay() async throws {
        let rig = Rig(waits: true)
        await rig.controller.startDiscovery()
        try await waitUntil("车机出现在列表里") { await rig.controller.snapshot.receivers.rows.count == 1 }
        rig.script.setSaved(true)
        let row = try unwrap(await rig.controller.snapshot.receivers.rows.first)
        await rig.controller.cast(to: row)
        try await waitUntil("内容源起来了") { rig.world.captures.latestSource?.isStarted == true }
        try await rig.world.emitFrame(0)
        try await waitUntil("正在出画面") { isStreaming(await rig.controller.snapshot) }
        await rig.controller.stopCasting()
        let last = await rig.controller.snapshot.lastReceiver
        XCTAssertEqual(last?.identity, "HU-CAR", "前提：它是上次用的那一台")

        rig.script.setSaved(false)
        rig.sink.holdConnects()
        await rig.controller.cast(to: row)
        try await waitUntil("正在连") { rig.sink.connectsBegun == 2 }
        try rig.source().report(SourceActivity(hasAskedPhone: true))
        try await waitUntil("发出去了：开始掐表") { rig.probes == ["state=asked limitMs=3000"] }
        rig.world.clock.advance(by: .seconds(3))
        try await waitUntil("到点：经蓝牙向车机要") { rig.script.asks == 1 }
        for _ in 0..<200 { await Task.yield() }
        XCTAssertEqual(rig.script.waitingAsks, 0, "用户点的：不走控制器自己接着办的那个口子")
        let snapshot = await rig.controller.snapshot
        XCTAssertNil(snapshot.autoRetry)
        XCTAssertEqual(rig.autoAsks, [])
        rig.sink.releaseConnects()
    }

    /// 控制器自己去要着的时候，蓝牙那一头回来说「车机的网已经通了」（没给热点）：照清单里那一台投的这一次也照
    /// 自动的算。
    func testACarThatSaysTheNetworkIsUpAfterAnAutomaticAskIsCastAsAutomatic() async throws {
        let rig = Rig(waits: true)
        try await askedAutomatically(rig)
        let taken = await rig.controller.castToCarAlreadyOnTheNetwork(via: HeldSink.sinkID)
        XCTAssertEqual(taken, .taken)
        XCTAssertEqual(rig.starts, ["user", "auto", "auto"])
        rig.sink.releaseConnects()
        await rig.controller.stopCasting()

        // 对照：用户点的蓝牙那一组走到这里的，是用户的。
        let tapped = Rig(waits: true)
        await tapped.controller.startDiscovery()
        try await waitUntil("车机出现在列表里") { await tapped.controller.snapshot.receivers.rows.count == 1 }
        tapped.sink.holdConnects()
        _ = await tapped.controller.castToCarAlreadyOnTheNetwork(via: HeldSink.sinkID)
        XCTAssertEqual(tapped.starts, ["user"])
        tapped.sink.releaseConnects()
        await tapped.controller.stopCasting()
    }

    /// 控制器自己去要着的时候**用户自己动了手**，蓝牙那一头之后回来开投的就算他点的，两种：他点了清单里那一台
    /// （又一遍试投、又到点，这回走用户的口子去要）；手机这时已经不在车机的网段上、他点了那一台（不开投，直接走
    /// 用户的口子去要）。
    func testOnceTheUserActsDuringAnAutomaticAskWhatComesBackCountsAsTheirs() async throws {
        let wifi = CarWiFiCredentials(networkName: "Car-AP", password: "car-pass-12")
        // 点了清单里那一台。
        let tapped = Rig(waits: true)
        try await askedAutomatically(tapped)
        let row = try unwrap(await tapped.controller.snapshot.receivers.rows.first)
        await tapped.controller.cast(to: row)
        try await waitUntil("用户点的那一遍在连") { tapped.sink.connectsBegun == 3 }
        let casting = await tapped.controller.snapshot
        XCTAssertNil(casting.autoRetry, "有一次投屏了：那一段收起来")
        try tapped.source().report(SourceActivity(hasAskedPhone: true))
        try await waitUntil("发出去了：又掐表") {
            tapped.probes.filter { $0.hasPrefix("state=asked") }.count == 2
        }
        tapped.world.clock.advance(by: .seconds(3))
        try await waitUntil("到点：走用户的口子去要") { tapped.script.asks == 1 }
        XCTAssertEqual(tapped.script.waitingAsks, 1, "控制器自己的那个口子没有再叫")
        tapped.sink.releaseConnects()
        _ = await tapped.controller.castToCarHeardOverBluetooth(
            named: "车机", wifi: wifi, via: HeldSink.sinkID)
        XCTAssertEqual(tapped.starts, ["user", "auto", "user", "user"])
        await tapped.controller.stopCasting()

        // 手机已经不在车机的网段上，点了那一台。
        let moved = Rig(waits: true)
        try await askedAutomatically(moved)
        moved.addresses.set([Self.atHome])
        await moved.controller.refreshLocalAddresses()
        let listed = try unwrap(await moved.controller.snapshot.receivers.rows.first)
        await moved.controller.cast(to: listed)
        XCTAssertEqual(moved.probes.last, "state=skipped why=not_on_network next=ask_car")
        XCTAssertEqual(moved.script.asks, 1)
        let asked = await moved.controller.snapshot
        XCTAssertNil(asked.autoRetry, "用户自己去要了：不再是控制器自己接着办的那一段")
        moved.sink.releaseConnects()
        _ = await moved.controller.castToCarHeardOverBluetooth(
            named: "车机", wifi: wifi, via: HeldSink.sinkID)
        XCTAssertEqual(moved.starts, ["user", "auto", "user"])
        await moved.controller.stopCasting()
    }

    // MARK: 车机在蓝牙里说「网已经通了」

    /// 蓝牙里车机说网已经通了、没给热点：直接投清单里的那台车机。名下没存着
    /// 热点的不带凭据试投；**这一次试投没等来手机不再回头找蓝牙**——刚从蓝牙那一头来的。清单里没有车机、已经
    /// 在投了：不接。名下存着真的：照平常带着投。
    func testWhenTheCarSaysTheNetworkIsAlreadyUpTheListedCarIsCastWithoutGoingBackToBluetooth() async throws {
        let rig = Rig()
        let notListed = await rig.controller.castToCarAlreadyOnTheNetwork(via: HeldSink.sinkID)
        XCTAssertEqual(notListed, .notTaken, "还没找到车机：没法投")
        let stages = { rig.world.notes.notes(about: "ble.cast.stage").map { $0.fields.map(\.value) } }
        XCTAssertEqual(stages(), [["not_taken", "car_not_listed"]])

        await rig.controller.startDiscovery()
        try await waitUntil("车机出现在列表里") { await rig.controller.snapshot.receivers.rows.count == 1 }
        rig.sink.holdConnects()
        let taken = await rig.controller.castToCarAlreadyOnTheNetwork(via: HeldSink.sinkID)
        XCTAssertEqual(taken, .taken)
        try await waitUntil("正在连，卡在接收端那一头") { rig.sink.connectsBegun == 1 }
        XCTAssertEqual(rig.script.requests.map(\.probesWithoutCredentials), [true])
        XCTAssertEqual(stages().last, ["already_up"])
        let again = await rig.controller.castToCarAlreadyOnTheNetwork(via: HeldSink.sinkID)
        XCTAssertEqual(again, .alreadyCasting, "已经在投了：不接")

        try rig.source().report(SourceActivity(hasAskedPhone: true))
        try await waitUntil("发出去了：开始掐表") { rig.probes == ["state=asked limitMs=3000"] }
        rig.world.clock.advance(by: .seconds(3))
        try await waitUntil("到点：这一次收场") { await rig.controller.snapshot.session == nil }
        for _ in 0..<200 { await Task.yield() }
        XCTAssertEqual(rig.probes.last, "state=timed_out afterMs=3000 next=none")
        XCTAssertEqual(rig.script.asks, 0, "不再回头找蓝牙")
        rig.sink.releaseConnects()

        // 名下没存着、可手机的 Wi‑Fi 不在它的网段上：照平常投，不试投（试投那一组只在手机已在车机网段上时发）。
        let away = Rig(phone: Self.atHome)
        await away.controller.startDiscovery()
        try await waitUntil("车机出现在列表里") { await away.controller.snapshot.receivers.rows.count == 1 }
        away.sink.holdConnects()
        let plain = await away.controller.castToCarAlreadyOnTheNetwork(via: HeldSink.sinkID)
        XCTAssertEqual(plain, .taken)
        try await waitUntil("正在连") { away.sink.connectsBegun == 1 }
        XCTAssertEqual(away.script.requests.map(\.probesWithoutCredentials), [false])
        XCTAssertEqual(away.script.asks, 0)
        away.sink.releaseConnects()
        await away.controller.stopCasting()

        // 名下存着真的：照平常带着投，不试投。
        let saved = Rig()
        saved.script.setSaved(true)
        await saved.controller.startDiscovery()
        try await waitUntil("车机出现在列表里") { await saved.controller.snapshot.receivers.rows.count == 1 }
        saved.sink.holdConnects()
        let usual = await saved.controller.castToCarAlreadyOnTheNetwork(via: HeldSink.sinkID)
        XCTAssertEqual(usual, .taken)
        try await waitUntil("正在连") { saved.sink.connectsBegun == 1 }
        XCTAssertEqual(saved.script.requests.map(\.probesWithoutCredentials), [false])
        saved.sink.releaseConnects()
        await saved.controller.stopCasting()
    }

    // MARK: 试投没成的那一台不再自己连；停止管得住刚转去的蓝牙

    /// 用户自己投成一次、停掉（它是「上次用的」），名下那一份没了，它下线、过了十分钟又出现（下一次上车——
    /// 用户点的停止要满了时限才放开）：自动连上、试投，卡在接收端那一头。
    private func autoConnectedProbe(_ rig: Rig) async throws {
        await rig.controller.startDiscovery()
        try await waitUntil("车机出现在列表里") { await rig.controller.snapshot.receivers.rows.count == 1 }
        rig.script.setSaved(true)
        await rig.controller.cast(to: try unwrap(await rig.controller.snapshot.receivers.rows.first))
        try await waitUntil("内容源起来了") { rig.world.captures.latestSource?.isStarted == true }
        try await rig.world.emitFrame(0)
        try await waitUntil("正在出画面") { isStreaming(await rig.controller.snapshot) }
        await rig.controller.stopCasting()
        rig.script.setSaved(false)
        rig.sink.holdConnects()
        rig.sink.goOffline()
        try await waitUntil("下线了") { await rig.controller.snapshot.receivers.rows.isEmpty }
        rig.world.clock.advance(by: CastController.idleLongEnoughToRearm)
        rig.sink.comeOnline()
        try await waitUntil("自动连上了，卡在接收端那一头") { rig.sink.connectsBegun == 2 }
    }

    /// 照实车的样子摆：连上两三秒车机就从清单里消失，收场之后两秒左右又出现。试投到点没成的那一台再出现时
    /// **不自动连**（和别的「根本没开始成」的一样，按住到用户动手）——不按住就是每 5 秒自动试投一圈。再来一轮
    /// 也一样。用户自己点它照样投。
    func testACarWhoseProbeTimedOutIsNotAutoConnectedAgainWhenItReappears() async throws {
        let rig = Rig()
        try await autoConnectedProbe(rig)
        let starts = { rig.world.notes.notes(about: "cast.start").count }
        XCTAssertEqual(starts(), 2)
        try rig.source().report(SourceActivity(hasAskedPhone: true))
        try await waitUntil("发出去了：开始掐表") { rig.probes == ["state=asked limitMs=3000"] }

        rig.world.clock.advance(by: .seconds(2))
        rig.sink.goOffline()
        try await waitUntil("连上 2 秒：车机从清单里消失") { await rig.controller.snapshot.receivers.rows.isEmpty }
        rig.world.clock.advance(by: .seconds(1))
        try await waitUntil("3 秒到点：这一次收场") { await rig.controller.snapshot.session == nil }
        for round in 1...2 {
            rig.world.clock.advance(by: .seconds(2))
            rig.sink.comeOnline()
            try await waitUntil("收场后 2 秒：车机又在清单里") {
                await rig.controller.snapshot.receivers.rows.count == 1
            }
            for _ in 0..<300 { await Task.yield() }
            let snapshot = await rig.controller.snapshot
            XCTAssertNil(snapshot.session, "第 \(round) 轮：没有再自动试投")
            XCTAssertEqual(starts(), 2, "第 \(round) 轮")
            XCTAssertEqual(rig.sink.connectsBegun, 2, "第 \(round) 轮")
            rig.sink.goOffline()
            try await waitUntil("又消失") { await rig.controller.snapshot.receivers.rows.isEmpty }
        }

        // 用户自己点它：照样投（这一下把按着的放开）。
        rig.sink.comeOnline()
        try await waitUntil("又在清单里") { await rig.controller.snapshot.receivers.rows.count == 1 }
        await rig.controller.cast(to: try unwrap(await rig.controller.snapshot.receivers.rows.first))
        try await waitUntil("用户点的那一次开始了") { rig.sink.connectsBegun == 3 }
        XCTAssertEqual(starts(), 3)
        rig.sink.releaseConnects()
        await rig.controller.stopCasting()
    }

    /// 名下没存着真的热点、手机又不在它的网段上：用户点的话是经蓝牙向车机要；自动连不去要（要到了就是替用户
    /// 换网）、也不照平常那样带着空的去投——不连，记一笔 `cast.auto.skipped why=no_wifi`（只记一回）。
    func testOffTheCarsNetworkWithNothingSavedTheCarIsNotAutoConnected() async throws {
        let rig = Rig(phone: Self.atHome, waits: true)
        await rig.controller.startDiscovery()
        try await waitUntil("车机出现在列表里") { await rig.controller.snapshot.receivers.rows.count == 1 }
        rig.script.setSaved(true)
        await rig.controller.cast(to: try unwrap(await rig.controller.snapshot.receivers.rows.first))
        try await waitUntil("内容源起来了") { rig.world.captures.latestSource?.isStarted == true }
        try await rig.world.emitFrame(0)
        try await waitUntil("正在出画面") { isStreaming(await rig.controller.snapshot) }
        await rig.controller.stopCasting()
        rig.script.setSaved(false)
        // 点过停止、它还在表里的那一段记不记 `why=stopped` 不归这一条管：不算在内。
        let skipped = {
            rig.world.notes.notes(about: "cast.auto.skipped").map { $0["why"] }.filter { $0 != "stopped" }
        }
        for _ in 1...2 {
            rig.sink.goOffline()
            try await waitUntil("下线了") { await rig.controller.snapshot.receivers.rows.isEmpty }
            // 下一次上车：过了十分钟（用户点的停止满了时限才放开），拦着它的就只剩「手机不在它的网段上」。
            rig.world.clock.advance(by: CastController.idleLongEnoughToRearm)
            rig.sink.comeOnline()
            try await waitUntil("又出现了") { await rig.controller.snapshot.receivers.rows.count == 1 }
            for _ in 0..<300 { await Task.yield() }
        }
        let snapshot = await rig.controller.snapshot
        XCTAssertNil(snapshot.session, "没有自动连")
        XCTAssertEqual(rig.world.notes.notes(about: "cast.start").count, 1)
        XCTAssertEqual([rig.script.asks, rig.script.waitingAsks], [0, 0], "手机不在它的网段上：自动连不去要")
        XCTAssertEqual(skipped().first, "no_wifi")
    }

    /// 试投到点、控制器转去经蓝牙向车机要——这一次投屏已经不在了。这时用户点「停止」：向车机要着的那一回也
    /// 停（`HotspotFlow.stopAsking`），不然蓝牙接着连车机、拿到热点还会自己开投。
    func testStoppingRightAfterTheProbeTurnedToBluetoothStopsTheAskingToo() async throws {
        let rig = Rig()
        try await rig.tapTheCar()
        try await waitUntil("正在连，卡在接收端那一头") { rig.sink.connectsBegun == 1 }
        try rig.source().report(SourceActivity(hasAskedPhone: true))
        try await waitUntil("发出去了：开始掐表") { rig.probes == ["state=asked limitMs=3000"] }
        rig.world.clock.advance(by: .seconds(3))
        try await waitUntil("到点：经蓝牙向车机要") { rig.script.asks == 1 }
        let gone = await rig.controller.snapshot
        XCTAssertNil(gone.session, "前提：这一次投屏已经不在了，控制器这一头没有东西可停")

        await rig.controller.stopCasting()
        XCTAssertEqual(rig.script.events, ["cast_began", "ask_car", "stop_asking"])
        rig.sink.releaseConnects()
    }

    // MARK: 退到后台了的不找蓝牙

    /// 掐表的那 3 秒里 App 退到了后台：到点照样收掉这一次，可不经蓝牙向车机要（`next=none`）——蓝牙那一头「退
    /// 后台就收」的那一下已经过去了，这时新起的连接不受它管。回到前台之后到点的照旧要。
    func testAProbeThatTimesOutInTheBackgroundDoesNotStartBluetooth() async throws {
        let rig = Rig()
        try await rig.tapTheCar()
        try await waitUntil("正在连，卡在接收端那一头") { rig.sink.connectsBegun == 1 }
        try rig.source().report(SourceActivity(hasAskedPhone: true))
        try await waitUntil("发出去了：开始掐表") { rig.probes == ["state=asked limitMs=3000"] }
        await rig.controller.applicationDidEnterBackground()
        rig.world.clock.advance(by: .seconds(3))
        try await waitUntil("到点：这一次收场") { await rig.controller.snapshot.session == nil }
        for _ in 0..<200 { await Task.yield() }
        XCTAssertEqual(rig.probes.last, "state=timed_out afterMs=3000 next=none")
        XCTAssertEqual(rig.script.asks, 0, "在后台：不起蓝牙")
        let reason = await rig.controller.snapshot.lastFailure?.reason
        XCTAssertEqual(reason, .phoneDidNotConnect)
        rig.sink.releaseConnects()
        // 在后台、什么都没在投了：这一次的收尾做完，找车机也停下（和别的收场一样）。
        XCTAssertEqual(rig.sink.discoveriesBegun, 1)
        try await waitUntil("在后台收了场：不再找车机") { rig.sink.discoveriesEnded == 1 }

        // 退过后台、又回到了前台的：到点照旧经蓝牙要。
        let back = Rig()
        try await back.tapTheCar()
        try await waitUntil("正在连") { back.sink.connectsBegun == 1 }
        try back.source().report(SourceActivity(hasAskedPhone: true))
        try await waitUntil("发出去了：开始掐表") { back.probes == ["state=asked limitMs=3000"] }
        await back.controller.applicationDidEnterBackground()
        await back.controller.applicationWillEnterForeground()
        back.world.clock.advance(by: .seconds(3))
        try await waitUntil("到点：经蓝牙向车机要") { back.script.asks == 1 }
        XCTAssertEqual(back.probes.last, "state=timed_out afterMs=3000 next=ask_car")
        back.sink.releaseConnects()
    }

    /// 手机不在车机的网段上、名下没存着：本该不开投、直接经蓝牙要——App 已经在后台的不要，记 `next=none`。
    func testOffTheCarsNetworkInTheBackgroundTheCarIsNotAsked() async throws {
        let rig = Rig(phone: Self.atHome)
        await rig.controller.startDiscovery()
        try await waitUntil("车机出现在列表里") { await rig.controller.snapshot.receivers.rows.count == 1 }
        let row = try unwrap(await rig.controller.snapshot.receivers.rows.first)
        await rig.controller.applicationDidEnterBackground()
        await rig.controller.cast(to: row)
        XCTAssertEqual(rig.probes, ["state=skipped why=not_on_network next=none"])
        XCTAssertEqual(rig.script.asks, 0)
        XCTAssertEqual(rig.script.requests.count, 0, "也不开投")
        XCTAssertEqual(rig.script.events, [])
    }

    // MARK: 画面格式变了重来的那一趟

    /// 手机还没连进来，接收端换了画面格式、内容源跟不上，控制器停了重来：重来的那一趟还是试投，新的内容源说
    /// 「那一句发出去了」时重新掐 3 秒，到点照旧收场、经蓝牙向车机要（还是用户点的那一次）。重来不算新的一次
    /// 开投：不再说「开投了」。
    func testARestartForANewPictureFormatBeforeThePhoneConnectsStillProbesAndAsksTheCar() async throws {
        let rig = Rig(reformats: false)
        await rig.controller.startDiscovery()
        try await waitUntil("车机出现在列表里") { await rig.controller.snapshot.receivers.rows.count == 1 }
        await rig.controller.cast(to: try unwrap(await rig.controller.snapshot.receivers.rows.first))
        try await waitUntil("连上了接收端，内容源起来了") {
            rig.sink.connects == 1 && rig.world.captures.latestSource?.isStarted == true
        }
        XCTAssertEqual(rig.probes, [], "那一句还没发出去：没掐表")

        try await restartForANewPictureFormat(rig)
        try rig.source().report(SourceActivity(hasAskedPhone: true))
        try await waitUntil("新的内容源发出去了：重新掐表") { rig.probes == ["state=asked limitMs=3000"] }
        rig.world.clock.advance(by: .seconds(3))
        try await waitUntil("到点：经蓝牙向车机要") { rig.script.asks == 1 }
        XCTAssertEqual(rig.probes.last, "state=timed_out afterMs=3000 next=ask_car")
        XCTAssertEqual(rig.script.events, ["cast_began", "ask_car"], "重来不算新的一次开投")

        // 车机在蓝牙里说「网已经通了」起的那一次（试投不成不再回头找蓝牙）：重来之后还是不找。
        let fromBluetooth = Rig(reformats: false)
        await fromBluetooth.controller.startDiscovery()
        try await waitUntil("车机出现在列表里") {
            await fromBluetooth.controller.snapshot.receivers.rows.count == 1
        }
        let taken = await fromBluetooth.controller.castToCarAlreadyOnTheNetwork(via: HeldSink.sinkID)
        XCTAssertEqual(taken, .taken)
        try await waitUntil("连上了接收端，内容源起来了") {
            fromBluetooth.sink.connects == 1 && fromBluetooth.world.captures.latestSource?.isStarted == true
        }
        try await restartForANewPictureFormat(fromBluetooth)
        try fromBluetooth.source().report(SourceActivity(hasAskedPhone: true))
        try await waitUntil("新的内容源发出去了：重新掐表") {
            fromBluetooth.probes == ["state=asked limitMs=3000"]
        }
        fromBluetooth.world.clock.advance(by: .seconds(3))
        try await waitUntil("到点：这一次收场") { await fromBluetooth.controller.snapshot.session == nil }
        for _ in 0..<200 { await Task.yield() }
        XCTAssertEqual(fromBluetooth.probes.last, "state=timed_out afterMs=3000 next=none")
        XCTAssertEqual(fromBluetooth.script.asks, 0)
    }

    /// 接收端断了、换了一档画面格式再连上：内容源换不了，控制器重新开始一次（`cast.start by=format`）。
    private func restartForANewPictureFormat(_ rig: Rig) async throws {
        rig.sink.setFormat(
            NegotiatedFormat(width: 1920, height: 1080, fps: 30, videoCodec: .h264, hasAudio: false))
        let dropped = rig.world.clock.scheduledCount
        rig.sink.dropSession()
        await rig.world.clock.pass(ReconnectPolicy().backoff, armedSince: dropped, "会话断了，重连前的退避")
        let world = rig.world
        try await waitUntil("重新开始的那一次：新的内容源起来了") {
            world.captures.count == 2 && world.captures.latestSource?.isStarted == true
        }
        XCTAssertEqual(world.notes.notes(about: "cast.start").map { $0["by"] }, ["user", "format"])
        XCTAssertEqual(rig.script.requests.map(\.probesWithoutCredentials), [true, true], "重来的那一趟还是试投")
    }

    // MARK: 投着时断了的那一笔

    /// 网络还在、接收端那一头断了：那一笔照样记，`wifi=1`；个人热点开着的 `hotspot=1`。（Wi‑Fi 掉了的那几种在
    /// `BluetoothOneTapCastScenarioTests.testADropNotesWhetherThePersonalHotspotWasOnAndTheWiFiGone`。）
    func testADropWithTheNetworkStillUpSaysSoAndWhetherTheHotspotIsOn() async throws {
        let hotspot = LocalAddress(interfaceName: "bridge100", address: "172.20.10.1", prefixLength: 28)
        for (addresses, expected) in [
            ([Self.onTheCarsNetwork], "n=1 hotspot=0 wifi=1"),
            ([Self.onTheCarsNetwork, hotspot], "n=1 hotspot=1 wifi=1"),
        ] {
            let rig = Rig()
            rig.script.setSaved(true)
            await rig.controller.startDiscovery()
            try await waitUntil("车机出现在列表里") { await rig.controller.snapshot.receivers.rows.count == 1 }
            await rig.controller.cast(to: try unwrap(await rig.controller.snapshot.receivers.rows.first))
            try await waitUntil("内容源起来了") { rig.world.captures.latestSource?.isStarted == true }
            try await rig.world.emitFrame(0)
            try await waitUntil("正在出画面") { isStreaming(await rig.controller.snapshot) }
            let notes = rig.world.notes
            XCTAssertEqual(notes.notes(about: "cast.drop").count, 0)

            rig.addresses.set(addresses)
            rig.sink.holdConnects()
            rig.sink.dropSession()
            try await waitUntil("断了，记了一笔") { notes.notes(about: "cast.drop").count == 1 }
            let said = try XCTUnwrap(notes.notes(about: "cast.drop").first).fields.map {
                "\($0.name)=\($0.value)"
            }
            XCTAssertEqual(said.joined(separator: " "), expected)
            rig.sink.releaseConnects()
            await rig.controller.stopCasting()
        }
    }

    // MARK: 手机在不在车机的网段上

    func testThePhoneIsOnTheCarsNetworkWhenItsWiFiSharesTheSubnet() {
        let hotspot = LocalAddress(interfaceName: "bridge100", address: "192.168.43.2", prefixLength: 24)
        let cellular = LocalAddress(interfaceName: "pdp_ip0", address: "10.20.30.40", prefixLength: 8)
        func on(_ addresses: [LocalAddress], _ peer: DiscoveredPeer = Self.car) -> Bool {
            CastController.phoneIsOnNetwork(of: peer, among: addresses)
        }
        XCTAssertTrue(on([Self.onTheCarsNetwork]))
        XCTAssertTrue(on([cellular, Self.onTheCarsNetwork]))
        XCTAssertFalse(on([Self.atHome]), "Wi‑Fi 在别的网段上")
        XCTAssertFalse(on([hotspot]), "同网段的是手机自己开的热点那块网卡，不是 Wi‑Fi")
        XCTAssertFalse(on([]))
        XCTAssertFalse(
            on([Self.onTheCarsNetwork], DiscoveredPeer(id: "held-1", name: "没有地址的", sinkID: HeldSink.sinkID)))
        XCTAssertFalse(
            on(
                [LocalAddress(interfaceName: "en0", address: "192.168.43.65", prefixLength: 28)],
                DiscoveredPeer(id: "192.168.43.1:10930", name: "车机", sinkID: HeldSink.sinkID)),
            "掩码更窄：不在一个网段上")
    }
}
