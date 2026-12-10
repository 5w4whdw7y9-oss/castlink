import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CastLinkAppCore

/// 听用例指挥的接收端：寻找开没开、报哪些接收端都由用例说了算；连上就用固定的格式。
final class ListedSink: ProjectionSink, @unchecked Sendable {
    let id: SinkID
    private let format = NegotiatedFormat(
        width: 1280, height: 720, fps: 30, videoCodec: .h264, hasAudio: false)
    private let lock = NSLock()
    private var listeners: [Int: AsyncThrowingStream<PeerEvent, any Error>.Continuation] = [:]
    private var started = 0

    init(_ raw: String) { id = SinkID(raw) }

    var capabilities: SinkCapabilities {
        SinkCapabilities(
            codecs: [.h264], maxWidth: format.width, maxHeight: format.height, maxFPS: format.fps,
            wantsAudio: false, sendsInput: false)
    }

    /// 一共开过几次寻找。
    var searchesStarted: Int { lock.withLock { started } }
    /// 现在开着几个寻找。
    var searchesOpen: Int { lock.withLock { listeners.count } }

    func discover(env: RuntimeEnv) -> AsyncStream<DiscoveredPeer> { AsyncStream { $0.finish() } }

    func peerEvents(env: RuntimeEnv) -> AsyncThrowingStream<PeerEvent, any Error> {
        AsyncThrowingStream { continuation in
            let number = lock.withLock { () -> Int in
                started += 1
                listeners[started] = continuation
                return started
            }
            continuation.onTermination = { [weak self] _ in self?.closed(number) }
        }
    }

    private func closed(_ number: Int) { lock.withLock { listeners[number] = nil } }

    func peer(_ name: String) -> DiscoveredPeer {
        DiscoveredPeer(id: "\(name):1", name: name, sinkID: id, identity: name)
    }

    /// 报给现在开着的寻找。
    func report(_ event: PeerEvent) {
        for listener in lock.withLock({ Array(listeners.values) }) { listener.yield(event) }
    }

    /// 现在开着的寻找以这个错误结束。
    func fail(_ error: any Error) {
        for listener in lock.withLock({ Array(listeners.values) }) { listener.finish(throwing: error) }
    }

    func connect(to peer: DiscoveredPeer, env: RuntimeEnv) async throws -> any SinkSession {
        Session(negotiated: format)
    }

    private struct Session: SinkSession {
        let negotiated: NegotiatedFormat
        var inputEvents: AsyncStream<InputEvent> { AsyncStream { _ in } }
        func send(_ frame: MediaFrame) async throws {}
        func teardown() async {}
    }
}

/// 投屏协议（接收端的种类）一次只用一种：只找选定的那一种，列表里只有它的，换的时候把原来的收干净。
final class CastControllerProtocolTests: XCTestCase {
    private let first = ListedSink("first")
    private let second = ListedSink("second")

    /// 墙上的钟归用例拨：「重新打开 App」的那几条把重开摆到点停止的十分钟之后（之内重开是不自动连的）。
    private let wall = TestWallClock()

    private func controller(_ world: World, sinks: [any ProjectionSink]? = nil) -> CastController {
        var environment = CastEnvironment(
            runtime: world.runtime, sinks: sinks ?? [first, second], sources: world.sources,
            store: world.store)
        let wall = self.wall
        environment.wallClock = { wall.now }
        return CastController(environment)
    }

    private func names(_ controller: CastController) async -> [String] {
        await controller.snapshot.receivers.rows.map(\.peer.name)
    }

    func testTheFirstRegisteredProtocolIsTheDefaultAndOnlyItIsSearched() async throws {
        let world = World()
        let controller = controller(world)
        let initial = await controller.snapshot
        XCTAssertEqual(initial.receiverProtocols, [first.id, second.id], "按注册的次序")
        XCTAssertEqual(initial.selectedReceiverProtocol, first.id)
        XCTAssertNil(initial.settings.preferredReceiverProtocol, "没选过：存档里不写死")

        await controller.startDiscovery()
        let (first, second) = (self.first, self.second)
        try await waitUntil("选定的那一种开始找") { first.searchesOpen == 1 }
        first.report(.appeared(first.peer("甲")))
        try await waitUntil("它的接收端进了列表") { await controller.snapshot.receivers.rows.count == 1 }
        let listed = await names(controller)
        XCTAssertEqual(listed, ["甲"])
        XCTAssertEqual(second.searchesStarted, 0, "另一种没人去找")
    }

    func testSwitchingStopsTheOldSearchDropsItsReceiversAndProblemsAndSearchesTheNewOne() async throws {
        let world = World()
        let controller = controller(world)
        await controller.startDiscovery()
        let (first, second) = (self.first, self.second)
        try await waitUntil("开始找") { first.searchesOpen == 1 }
        first.report(.appeared(first.peer("甲")))
        try await waitUntil("甲进了列表") { await controller.snapshot.receivers.rows.count == 1 }
        first.fail(ServiceDiscoveryError.permissionDenied)
        try await waitUntil("原来那一种的寻找出了问题") {
            await controller.snapshot.receivers.issues[first.id] == .localNetworkPermissionDenied
        }

        await controller.selectReceiverProtocol(second.id)
        let switched = await controller.snapshot
        XCTAssertEqual(switched.selectedReceiverProtocol, second.id)
        XCTAssertEqual(switched.settings.preferredReceiverProtocol, "second")
        XCTAssertTrue(switched.receivers.rows.isEmpty, "原来那一种的接收端从表里拿掉")
        XCTAssertTrue(switched.receivers.issues.isEmpty, "它的问题也拿掉")
        try await waitUntil("改找新的这一种") { second.searchesOpen == 1 }
        XCTAssertEqual(first.searchesOpen, 0, "原来那一种不再找")

        second.report(.appeared(second.peer("乙")))
        try await waitUntil("新的这一种的接收端进了列表") { await controller.snapshot.receivers.rows.count == 1 }
        let listed = await names(controller)
        XCTAssertEqual(listed, ["乙"])

        // 换回来：重新找，之前列过的不会凭空回来。
        await controller.selectReceiverProtocol(first.id)
        try await waitUntil("换回来之后重新找") { first.searchesOpen == 1 && second.searchesOpen == 0 }
        let back = await controller.snapshot
        XCTAssertTrue(back.receivers.rows.isEmpty)
        XCTAssertEqual(first.searchesStarted, 2)
    }

    /// 没在找接收端的时候换（界面不在前台、或者还没开始找）：只是记下，不因此开始找。
    func testSwitchingWhileNotSearchingDoesNotStartASearch() async throws {
        let world = World()
        let controller = controller(world)
        await controller.selectReceiverProtocol(second.id)
        let selected = await controller.snapshot.selectedReceiverProtocol
        XCTAssertEqual(selected, second.id)
        XCTAssertEqual(second.searchesStarted, 0)

        await controller.startDiscovery()
        let (first, second) = (self.first, self.second)
        try await waitUntil("开始找的是选定的那一种") { second.searchesOpen == 1 }
        XCTAssertEqual(first.searchesStarted, 0)
        await controller.stopDiscovery()
        try await waitUntil("停了") { second.searchesOpen == 0 }
        await controller.selectReceiverProtocol(first.id)
        XCTAssertEqual(first.searchesStarted, 0, "停着的时候换，不开始找")
    }

    func testTheChoiceIsRememberedAndAProtocolNoLongerRegisteredFallsBackToTheFirst() async throws {
        let world = World()
        let controller = controller(world)
        await controller.selectReceiverProtocol(second.id)

        let relaunched = self.controller(world)
        let restored = await relaunched.snapshot.selectedReceiverProtocol
        XCTAssertEqual(restored, second.id, "下次打开还是选的那一种")

        let without = self.controller(world, sinks: [first])
        let fallback = await without.snapshot
        XCTAssertEqual(fallback.receiverProtocols, [first.id])
        XCTAssertEqual(fallback.selectedReceiverProtocol, first.id, "选的那一种这次没注册：用第一个")
        XCTAssertEqual(fallback.settings.preferredReceiverProtocol, "second", "存档不改写：它回来了还是它")
    }

    func testSelectingAnUnknownProtocolChangesNothing() async throws {
        let world = World()
        let controller = controller(world)
        await controller.selectReceiverProtocol(SinkID("no-such"))
        let snapshot = await controller.snapshot
        XCTAssertEqual(snapshot.selectedReceiverProtocol, first.id)
        XCTAssertNil(snapshot.settings.preferredReceiverProtocol)
    }

    /// 进度只在选定协议的那一行上显示，所以投屏进行中不让换协议：这一项不生效，别的设置照改，投屏不受打扰。
    /// 停了之后才换得了。
    func testTheProtocolCannotBeChangedWhileCasting() async throws {
        let world = World()
        let controller = controller(world)
        await controller.startDiscovery()
        let (first, second) = (self.first, self.second)
        try await waitUntil("开始找") { first.searchesOpen == 1 }
        first.report(.appeared(first.peer("甲")))
        try await waitUntil("甲进了列表") { await controller.snapshot.receivers.rows.count == 1 }
        let row = try unwrap(await controller.snapshot.receivers.rows.first)
        await controller.cast(to: row)
        try await waitUntil("投上了") { isStreaming(await controller.snapshot) }

        await controller.selectReceiverProtocol(second.id)
        var settings = await controller.snapshot.settings
        settings.preferredReceiverProtocol = "second"
        settings.maxFrameRate = 30
        await controller.updateSettings(settings)

        let during = await controller.snapshot
        XCTAssertEqual(during.selectedReceiverProtocol, first.id, "投着的时候换不了")
        XCTAssertNil(during.settings.preferredReceiverProtocol, "存下来的也没变")
        XCTAssertEqual(during.settings.maxFrameRate, 30, "同一次里别的设置照改")
        XCTAssertTrue(isStreaming(during), "投屏不受打扰")
        XCTAssertEqual(during.session?.peer.sinkID, first.id)
        XCTAssertEqual(during.receivers.rows.map(\.peer.name), ["甲"])
        XCTAssertEqual(second.searchesStarted, 0)
        XCTAssertEqual(first.searchesOpen, 1, "原来那一种照常找着")
        let stored = SettingsStore(store: world.store).load()
        XCTAssertNil(stored.preferredReceiverProtocol)
        XCTAssertEqual(stored.maxFrameRate, 30)

        await controller.stopCasting()
        let stopped = await controller.snapshot
        XCTAssertEqual(stopped.lastEnding?.peer.sinkID, first.id)
        await controller.selectReceiverProtocol(second.id)
        let after = await controller.snapshot
        XCTAssertEqual(after.selectedReceiverProtocol, second.id, "停了之后就能换")
        XCTAssertTrue(after.receivers.rows.isEmpty)
        XCTAssertNil(after.lastEnding, "上一次投屏是原来那一种的：换了协议不再提它（首页上没有它的行）")
        try await waitUntil("改找新的这一种") { second.searchesOpen == 1 && first.searchesOpen == 0 }
        XCTAssertEqual(world.notes.notes(about: "cast.end").map { $0["cause"] }, ["stoppedInApp"])
    }

    /// 有投屏时它一定是投给选定的那一种的：别的协议的接收端投不了（手填的报错，点到的旧行不理）。
    func testReceiversOfAnotherProtocolCannotBeCast() async throws {
        let world = World()
        let controller = controller(world)
        do {
            try await controller.cast(toHost: "10.0.0.9", port: 80, via: second.id)
            XCTFail("不是选定的那一种，应当报错")
        } catch {
            XCTAssertEqual(error as? ManualReceiverError, .unknownProtocol)
        }
        await controller.cast(to: ReceiverRow(peer: second.peer("乙"), isLastUsed: false))
        let snapshot = await controller.snapshot
        XCTAssertNil(snapshot.session)
        XCTAssertNil(snapshot.lastEnding)
        XCTAssertTrue(world.notes.notes(about: "cast.start").isEmpty)

        try await controller.cast(toHost: "10.0.0.9", port: 80, via: first.id)
        try await waitUntil("选定的那一种照常能投") { isStreaming(await controller.snapshot) }
        let peer = await controller.snapshot.session?.peer
        XCTAssertEqual(peer?.sinkID, first.id)

        // 正投着的时候点到别的协议的行：同样不理，正在投的这一次不受打扰。
        await controller.cast(to: ReceiverRow(peer: second.peer("乙"), isLastUsed: false))
        let undisturbed = await controller.snapshot
        XCTAssertTrue(isStreaming(undisturbed))
        XCTAssertEqual(undisturbed.session?.peer.sinkID, first.id)
        XCTAssertNil(undisturbed.lastEnding)
        XCTAssertEqual(world.notes.notes(about: "cast.start").count, 1)
        await controller.stopCasting()
    }

    /// 自动连上次用的接收端只在选定的那一种里：另一种没人去找，它出现不了。
    func testTheLastUsedReceiverIsOnlyAutoConnectedWithinTheSelectedProtocol() async throws {
        let world = World()
        let controller = controller(world)
        await controller.selectReceiverProtocol(second.id)
        await controller.startDiscovery()
        let (first, second) = (self.first, self.second)
        try await waitUntil("开始找") { second.searchesOpen == 1 }
        second.report(.appeared(second.peer("乙")))
        try await waitUntil("乙进了列表") { await controller.snapshot.receivers.rows.count == 1 }
        await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
        try await waitUntil("投上了，记成用过的") { await controller.snapshot.lastReceiver != nil }
        await controller.stopCasting()
        await controller.selectReceiverProtocol(first.id)
        await controller.stopDiscovery()
        try await waitUntil("这一次运行收了") { first.searchesOpen == 0 && second.searchesOpen == 0 }

        // 重新打开 App（十分钟之后）：选的是另一种，上次用的那台属于没选的那一种。
        wall.passTheTenMinutesAfterAManualDisconnect()
        let relaunched = self.controller(world)
        await relaunched.startDiscovery()
        try await waitUntil("只找选定的那一种") { first.searchesOpen == 1 }
        first.report(.appeared(first.peer("乙")))
        try await waitUntil("同名的另一种接收端进了列表") { await relaunched.snapshot.receivers.rows.count == 1 }
        let idle = await relaunched.snapshot
        XCTAssertNil(idle.session, "名字一样、协议不一样，不是上次那台")
        XCTAssertEqual(second.searchesOpen, 0)

        // 用户在设置里换回它那一种：上次用的那台出现了也不自动连——他是在挑协议，不是要开始投。
        await relaunched.selectReceiverProtocol(second.id)
        try await waitUntil("换回它那一种，开始找") { second.searchesOpen == 1 }
        second.report(.appeared(second.peer("乙")))
        try await waitUntil("上次用的那台进了列表") {
            await relaunched.snapshot.receivers.rows.map(\.peer.name) == ["乙"]
        }
        let listed = await relaunched.snapshot
        XCTAssertNil(listed.session, "换协议的那一下不自动开投")
        XCTAssertEqual(world.notes.notes(about: "cast.start").count, 1, "到现在只有头一次运行里用户点的那一次")

        // 它下线再上线：照旧自动连（和用户喊停之后一样的规矩）。
        second.report(.disappeared(id: second.peer("乙").id))
        try await waitUntil("下线了") { await relaunched.snapshot.receivers.rows.isEmpty }
        second.report(.appeared(second.peer("乙")))
        try await waitUntil("又出现了，自动连上") { isStreaming(await relaunched.snapshot) }
        XCTAssertEqual(world.notes.notes(about: "cast.start").last?["by"], "auto")
        await relaunched.stopCasting()
    }

    /// 换了协议之后要投，用户自己点：照常投得上。重新打开 App（协议已经是这一种）时上次用的那台出现，照旧自动连。
    func testAfterSwitchingProtocolTheUserStartsTheCastAndTheNextLaunchStillAutoConnects() async throws {
        let world = World()
        let controller = controller(world)
        let (first, second) = (self.first, self.second)
        // 头一次运行：用第二种投过「乙」，然后换到第一种。
        await controller.selectReceiverProtocol(second.id)
        await controller.startDiscovery()
        try await waitUntil("开始找") { second.searchesOpen == 1 }
        second.report(.appeared(second.peer("乙")))
        try await waitUntil("乙进了列表") { await controller.snapshot.receivers.rows.count == 1 }
        await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
        try await waitUntil("投上了") { await controller.snapshot.lastReceiver != nil }
        await controller.stopCasting()
        await controller.selectReceiverProtocol(first.id)
        try await waitUntil("改找第一种") { first.searchesOpen == 1 && second.searchesOpen == 0 }

        // 同一次运行里换回第二种：不自动连；用户点了照常投上。
        await controller.selectReceiverProtocol(second.id)
        try await waitUntil("改找第二种") { second.searchesOpen == 1 }
        second.report(.appeared(second.peer("乙")))
        try await waitUntil("乙进了列表") { await controller.snapshot.receivers.rows.count == 1 }
        let idle = await controller.snapshot
        XCTAssertNil(idle.session)
        await controller.cast(to: try unwrap(idle.receivers.rows.first))
        try await waitUntil("用户点的：投上了") { isStreaming(await controller.snapshot) }
        XCTAssertEqual(world.notes.notes(about: "cast.start").last?["by"], "user")
        await controller.stopCasting()
        await controller.stopDiscovery()
        try await waitUntil("这一次运行收了") { first.searchesOpen == 0 && second.searchesOpen == 0 }

        // 重新打开 App（十分钟之后）：选着的就是第二种，上次用的那台出现——自动连。
        wall.passTheTenMinutesAfterAManualDisconnect()
        let relaunched = self.controller(world)
        await relaunched.startDiscovery()
        try await waitUntil("开始找") { second.searchesOpen == 1 }
        second.report(.appeared(second.peer("乙")))
        try await waitUntil("自动连上") { isStreaming(await relaunched.snapshot) }
        XCTAssertEqual(world.notes.notes(about: "cast.start").last?["by"], "auto")
        await relaunched.stopCasting()
    }
}
