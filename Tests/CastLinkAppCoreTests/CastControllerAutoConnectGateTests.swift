import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CastLinkAppCore

/// 自动连只连「现在点开始就能直接投」的那台：这条路要带
/// Wi‑Fi、而这一台名下没存的时候，用户点它界面会先弹表单——自动连不许绕过那张表单、不带 Wi‑Fi 白等 45 秒。
final class CastControllerAutoConnectGateTests: XCTestCase {
    private final class Answers: @unchecked Sendable {
        private let lock = NSLock()
        private var blocking: String? = "no_wifi"
        private var asked: [String] = []

        func set(_ why: String?) { lock.withLock { blocking = why } }
        var questions: [String] { lock.withLock { asked } }

        func answer(_ peer: DiscoveredPeer, _ snapshot: CastSnapshot) -> String? {
            lock.withLock {
                asked.append("\(peer.identity ?? "-") source=\(snapshot.selectedSource?.raw ?? "-")")
                return blocking
            }
        }
    }

    func testTheLastUsedReceiverIsNotAutoConnectedUntilItCanBeCastRightAway() async throws {
        let world = World()
        let sink = HeldSink()
        let answers = Answers()
        var environment = CastEnvironment(
            runtime: world.runtime, sinks: [sink], sources: world.sources, store: world.store)
        environment.autoConnectBlocker = { answers.answer($0, $1) }
        let controller = CastController(environment)
        let notes = world.notes
        // 点过停止、它还在表里的那一段，它报不报一下（记不记 `why=stopped`）看先后，不归这一条管：不算在内。
        let skipped = { notes.notes(about: "cast.auto.skipped").map { $0["why"] }.filter { $0 != "stopped" } }
        func settle() async {
            for _ in 0..<200 { await Task.yield() }
        }

        // 用户自己投成一次、停掉：它是「上次用的」。用户点的不问这一句。
        await controller.startDiscovery()
        try await waitUntil("接收端出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
        await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
        try await waitUntil("内容源起来了") { world.captures.latestSource?.isStarted == true }
        try await world.emitFrame(0)
        try await waitUntil("正在出画面") { isStreaming(await controller.snapshot) }
        await controller.stopCasting()
        XCTAssertEqual(answers.questions, [], "用户点的不问")

        // 下一次上车（点过停止，满了十分钟它再出现，自动连上着膛），可这一台名下没存 Wi‑Fi：不自动连，记一笔
        // 为什么；它再报几次也只记一笔。
        sink.goOffline()
        try await waitUntil("下线了") { await controller.snapshot.receivers.rows.isEmpty }
        world.clock.advance(by: CastController.idleLongEnoughToRearm)
        sink.comeOnline()
        try await waitUntil("又出现了") { await controller.snapshot.receivers.rows.count == 1 }
        await settle()
        sink.comeOnline()
        await settle()
        XCTAssertEqual(sink.connectsBegun, 1, "没有自动连")
        let idle = await controller.snapshot
        XCTAssertNil(idle.session)
        XCTAssertEqual(skipped(), ["no_wifi"], "同一个原因只记一次")
        XCTAssertEqual(
            answers.questions.first, "HELD-0001 source=\(TestScreenSource.sourceID.raw)", "问的是要连的那一台")

        // 用户给它填好了 Wi‑Fi：它再报上来的那一下就自动连（膛没退）。
        answers.set(nil)
        sink.comeOnline()
        try await waitUntil("自动连上了") { sink.connects == 2 }
        XCTAssertEqual(notes.notes(about: "cast.start").map { $0["by"] }, ["user", "auto"])
        XCTAssertEqual(skipped(), ["no_wifi"])
        await controller.stopCasting()

        // 下一回又不能了（还是那个原因）：中间开始过一次投屏，重新记一笔；它再下线、再出现，又是一笔——
        // 每一回「该自动连而没连」在记录里都看得到。
        answers.set("no_wifi")
        for round in 2...3 {
            sink.goOffline()
            try await waitUntil("下线了") { await controller.snapshot.receivers.rows.isEmpty }
            world.clock.advance(by: CastController.idleLongEnoughToRearm)
            sink.comeOnline()
            try await waitUntil("又出现了") { await controller.snapshot.receivers.rows.count == 1 }
            await settle()
            XCTAssertEqual(sink.connectsBegun, 2)
            XCTAssertEqual(skipped(), Array(repeating: "no_wifi", count: round))
        }
        // 原因换了也记。
        answers.set("wifi_unreadable")
        sink.comeOnline()
        try await waitUntil("换了原因，又记了一笔") {
            notes.notes(about: "cast.auto.skipped").filter { $0["why"] != "stopped" }.count == 4
        }
        XCTAssertEqual(skipped(), ["no_wifi", "no_wifi", "no_wifi", "wifi_unreadable"])
    }

    /// 组合根给的那一句（`CarWiFiForCast.autoConnectBlocker`）：这条路要带 Wi‑Fi 而这一台没存才拦；调试参数给了
    /// 覆盖值的算有；这条路不带 Wi‑Fi、没有金库的不拦。
    func testTheBlockerOnlyBlocksAReceiverWithoutSavedWiFiWhenTheCastNeedsIt() async throws {
        final class Shelf: @unchecked Sendable {
            private let lock = NSLock()
            private var item: Data?
            var storage: CarWiFiSecretStorage {
                CarWiFiSecretStorage(
                    read: { [self] in lock.withLock { item } },
                    write: { [self] data in lock.withLock { item = data } },
                    delete: { [self] in lock.withLock { item = nil } })
            }
        }
        let vault = CarWiFiVault(storage: Shelf().storage)
        let saved = DiscoveredPeer(id: "a:1", name: "记着的", sinkID: SinkID("easyconn"), identity: "HU-A")
        let fresh = DiscoveredPeer(id: "b:1", name: "新的", sinkID: SinkID("easyconn"), identity: "HU-B")
        try vault.save(
            networkName: "Car-AP", password: "car-pass-12", for: ReceiverInterfaceSize.key(for: saved))
        let world = World()
        let snapshot = CastController(
            CastEnvironment(
                runtime: world.runtime, sinks: [world.sink], sources: world.sources, store: world.store))

        func ask(
            _ peer: DiscoveredPeer, vault: CarWiFiVault?, override: CarWiFiCredentials? = nil,
            overWiFi: Bool = true
        ) async -> String? {
            let blocker = CarWiFiForCast.autoConnectBlocker(
                vault: vault, override: override, castsOverWiFi: { _ in overWiFi })
            return blocker(peer, await snapshot.snapshot)
        }
        let override = CarWiFiCredentials(networkName: "Home-5G", password: "x")
        let results = [
            await ask(saved, vault: vault), await ask(fresh, vault: vault),
            await ask(fresh, vault: vault, override: override),
            await ask(fresh, vault: vault, overWiFi: false),
            await ask(fresh, vault: nil),
        ]
        XCTAssertEqual(results, [nil, "no_wifi", nil, nil, nil])
    }

    /// 新的连接流程里组合根给的那几样：
    ///
    /// - 自动连之前的那一句（`probesOnCarNetwork`）：名下没存、可手机已经在这台车机的网段上的不拦（控制器不带
    ///   凭据试投一次）；不在它的网段上的照旧拦。
    /// - `CarWiFiForCast.hotspotFlow`：名下存没存着**真的**——密码空着存的不算；钥匙串读不出来是「不知道」。没有
    ///   金库、调试参数给了覆盖值的不给这一套（照老样子）。
    /// - `HotspotAsker`：后接上的口子，没接上之前叫它什么都不做，接上了叫的就是接上的那一个。
    func testWhatTheCompositionRootGivesTheNewConnectionFlow() async throws {
        final class Shelf: @unchecked Sendable {
            private let lock = NSLock()
            private var item: Data?
            private var broken = false
            struct Unreadable: Error {}
            func breakReads() { lock.withLock { broken = true } }
            var storage: CarWiFiSecretStorage {
                CarWiFiSecretStorage(
                    read: { [self] in
                        try lock.withLock {
                            if broken { throw Unreadable() }
                            return item
                        }
                    },
                    write: { [self] data in lock.withLock { item = data } },
                    delete: { [self] in lock.withLock { item = nil } })
            }
        }
        let shelf = Shelf()
        let vault = CarWiFiVault(storage: shelf.storage)
        func peer(_ identity: String, at address: String) -> DiscoveredPeer {
            DiscoveredPeer(
                id: "\(address):10930", name: identity, sinkID: SinkID("easyconn"), identity: identity)
        }
        let saved = peer("HU-SAVED", at: "192.168.43.1")
        let open = peer("HU-OPEN", at: "192.168.43.1")
        let fresh = peer("HU-FRESH", at: "192.168.43.1")
        let elsewhere = peer("HU-FAR", at: "192.0.2.10")
        try vault.save(
            networkName: "Car-AP", password: "car-pass-12", for: ReceiverInterfaceSize.key(for: saved))
        try vault.save(networkName: "Car-AP", password: "", for: ReceiverInterfaceSize.key(for: open))

        // 自动连之前的那一句：手机的 Wi‑Fi 在 192.168.43.x 上。
        let world = World()
        let addresses = VirtualLocalAddresses([
            LocalAddress(interfaceName: "en0", address: "192.168.43.65", prefixLength: 24)
        ])
        let controller = CastController(
            CastEnvironment(
                runtime: world.runtime, sinks: [world.sink], sources: world.sources, store: world.store,
                localAddresses: addresses))
        await controller.refreshLocalAddresses()
        let snapshot = await controller.snapshot
        XCTAssertEqual(snapshot.localAddresses.map(\.address), ["192.168.43.65"], "前提：快照里有手机的地址")
        func blocked(_ peer: DiscoveredPeer, probes: Bool) -> String? {
            CarWiFiForCast.autoConnectBlocker(
                vault: vault, override: nil, castsOverWiFi: { _ in true }, probesOnCarNetwork: probes)(
                    peer, snapshot)
        }
        XCTAssertEqual(
            [blocked(fresh, probes: true), blocked(elsewhere, probes: true), blocked(saved, probes: true)],
            [nil, "no_wifi", nil], "没存、在它的网段上：不拦；没存、不在：拦；存着：不拦")
        XCTAssertEqual(
            [blocked(fresh, probes: false), blocked(elsewhere, probes: false)], ["no_wifi", "no_wifi"],
            "没开这一项的照旧：没存就拦")
        // 密码空着存的：新流程里不算存着（和下面 `hasSavedHotspot` 一个口径）——在它的网段上不拦（试投），不在的
        // 照「没存」拦；老流程里没有密码的网络也是存着，不拦。
        let openAway = peer("HU-OPEN-FAR", at: "192.0.2.10")
        try vault.save(networkName: "Car-AP", password: "", for: ReceiverInterfaceSize.key(for: openAway))
        XCTAssertEqual(
            [blocked(open, probes: true), blocked(openAway, probes: true), blocked(openAway, probes: false)],
            [nil, "no_wifi", nil])

        // 名下存没存着真的。
        let asked = HotspotAsker()
        let flow = try XCTUnwrap(
            CarWiFiForCast.hotspotFlow(
                vault: vault, override: nil, castsOverWiFi: { $0.selectedSource != nil },
                askCar: { await asked.ask() }))
        XCTAssertEqual(
            [flow.hasSavedHotspot(saved), flow.hasSavedHotspot(open), flow.hasSavedHotspot(fresh)],
            [true, false, false], "带密码的算存着；密码空着的、没存过的不算")
        XCTAssertTrue(flow.applies(snapshot), "归不归新流程管：照组合根给的那一条规矩")
        XCTAssertNotNil(flow.askCar)
        shelf.breakReads()
        XCTAssertNil(flow.hasSavedHotspot(saved), "钥匙串读不出来：不知道")
        let override = CarWiFiCredentials(networkName: "Home-5G", password: "another-pass")
        XCTAssertNil(
            CarWiFiForCast.hotspotFlow(
                vault: vault, override: override, castsOverWiFi: { _ in true }, askCar: nil),
            "调试参数给了覆盖值：照老样子")
        XCTAssertNil(
            CarWiFiForCast.hotspotFlow(vault: nil, override: nil, castsOverWiFi: { _ in true }, askCar: nil),
            "没有金库：照老样子")

        // 后接上的口子。
        final class Count: @unchecked Sendable {
            private let lock = NSLock()
            private var times = 0
            var value: Int { lock.withLock { times } }
            func add() { lock.withLock { times += 1 } }
        }
        let count = Count()
        let yields = Count()
        await flow.askCar?()
        asked.castBegan()
        XCTAssertEqual([count.value, yields.value], [0, 0], "还没接上：什么都不做")
        asked.bind { count.add() }
        await flow.askCar?()
        asked.castBegan()
        XCTAssertEqual([count.value, yields.value], [1, 0], "只接了「向车机要」的：「开投了」那一声没处送")
        // 「开投了，蓝牙让开」「用户点了停止」那两声走同一个口子，送到接上的那一头。
        let stops = Count()
        await asked.stop()
        XCTAssertEqual(stops.value, 0, "「停止」那一声还没接上：什么都不做")
        let ends = Count()
        asked.castEnded()
        asked.bind(
            { count.add() }, castBegan: { yields.add() }, stop: { stops.add() }, castEnded: { ends.add() })
        asked.castBegan()
        await flow.askCar?()
        await asked.stop()
        XCTAssertEqual([count.value, yields.value, stops.value, ends.value], [2, 1, 1, 0])
        // 「这一次投屏收场了」也走这个口子（蓝牙那一头拿它决定留着的连接放不放）：接上了才送得到。
        asked.castEnded()
        XCTAssertEqual(ends.value, 1)
        // 组合根给了「停止」那一声的，控制器拿得到（`HotspotFlow.stopAsking`）；没给的没有。
        XCTAssertNil(flow.stopAsking)
        let stoppable = try XCTUnwrap(
            CarWiFiForCast.hotspotFlow(
                vault: vault, override: nil, castsOverWiFi: { _ in true }, askCar: { await asked.ask() },
                stopAsking: { await asked.stop() }))
        await stoppable.stopAsking?()
        XCTAssertEqual(stops.value, 2)
        // 「向车机要，等这一回收了场才回来」（控制器自己接着办的那一种叫的）：组合根给了才有；没接上连接器的
        // 时候没有可要的，照「没起来」答；接上了转过去，答什么带回来。
        XCTAssertNil(stoppable.askCarAndWait)
        let late = HotspotAsker()
        let waiting = try XCTUnwrap(
            CarWiFiForCast.hotspotFlow(
                vault: vault, override: nil, castsOverWiFi: { _ in true }, askCar: { await late.ask() },
                askCarAndWait: { await late.askAndWait() }))
        let unbound = await waiting.askCarAndWait?()
        XCTAssertEqual(unbound, BluetoothCarAskOutcome.calledOff, "连接器没接上：照「没起来」答")
        let waits = Count()
        late.bind(
            { count.add() },
            askAndWait: {
                waits.add()
                return BluetoothCarAskOutcome.failed(.carNotHeard)
            })
        let bound = await waiting.askCarAndWait?()
        XCTAssertEqual(bound, BluetoothCarAskOutcome.failed(.carNotHeard))
        XCTAssertEqual([waits.value, count.value], [1, 2], "叫的是等收场的那一个，不是叫完就回来的那一个")
        // 「此刻蓝牙里听不听得到车机」：组合根给了才有；连接器没接上照「听不到」答；接上了问的是连接器。
        XCTAssertNil(waiting.carIsHeard)
        let ears = HotspotAsker()
        let hearing = try XCTUnwrap(
            CarWiFiForCast.hotspotFlow(
                vault: vault, override: nil, castsOverWiFi: { _ in true }, askCar: { await ears.ask() },
                carIsHeard: { ears.hearsACar() }))
        XCTAssertEqual(hearing.carIsHeard?(), false, "连接器没接上：听不到")
        let heard = Count()
        ears.bind({ count.add() }, heard: { heard.value > 0 })
        XCTAssertEqual(hearing.carIsHeard?(), false)
        heard.add()
        XCTAssertEqual(hearing.carIsHeard?(), true, "连接器说听得到")
        // 「经蓝牙要到热点的那一次，在那个网络上找到了这台车机」：没接上连接器时没处送；接上了原样送到。
        final class Located: @unchecked Sendable {
            private let lock = NSLock()
            private var keys: [String] = []
            var all: [String] { lock.withLock { keys } }
            func add(_ key: String) { lock.withLock { keys.append(key) } }
        }
        let located = Located()
        HotspotAsker().carLocated("easyconn|HU-1")
        ears.bind({ count.add() }, located: { located.add($0) })
        ears.carLocated("easyconn|HU-1")
        XCTAssertEqual(located.all, ["easyconn|HU-1"])
    }
}
