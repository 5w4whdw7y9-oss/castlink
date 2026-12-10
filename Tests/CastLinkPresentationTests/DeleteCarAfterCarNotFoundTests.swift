import CastLinkCore
import CastLinkPorts
import CastLinkPresentation
import Foundation
import Simulation
import XCTest

@testable import CastLinkAppCore

/// 说了「未找到车机」（`carNotFound`，由蓝牙暂定 peer 发起并在认出车机前收场）之后删除该车机：
/// 快照里不得残留 `lastEnding` / `lastFailure`，展示层画出来的首页不得再有该车那一组、「未找到车机」或「重试」；
/// 之后这台车再次出现在局域网上时，当作未用过的新车机，不因之前的「未找到车机」自动连上。
final class DeleteCarAfterCarNotFoundTests: XCTestCase {
    private static let easyConn = SinkID("easyconn.reverse")
    private static let car = DiscoveredPeer(
        id: "192.168.43.2:10930", name: "我的车", sinkID: easyConn, identity: "HU-0001")
    private static let atHome = LocalAddress(
        interfaceName: "en0", address: "192.168.1.50", prefixLength: 24)

    func testDeletingCarAfterCarNotFoundClearsTentativeFailureFromSnapshotAndHomeAndDoesNotAutoConnectLater()
        async throws
    {
        let clock = VirtualClock()
        let store = InMemoryKeyValueStore()
        let wifi = InMemoryCarWiFiStore()
        let key = ReceiverInterfaceSize.key(for: Self.car)
        await wifi.save(networkName: "CarHotspot", password: "password123", for: key)
        ReceiverMemory(store: store).remember(Self.car)
        ReceiverMemory(store: store).rememberAddress(of: Self.car)

        let sink = QuietSink(id: Self.easyConn)
        let source = PassiveSource()
        var env = CastEnvironment(
            runtime: RuntimeEnv(
                clock: clock, random: DeterministicRandom(), fabric: InMemoryFabric()),
            sinks: [sink],
            sources: [SourceOption(id: source.id) { _ in source }],
            store: store,
            localAddresses: StaticAddresses([Self.atHome]))
        env.carWiFi = wifi
        env.allowsBluetoothCast = true
        env.hotspotFlow = HotspotFlow(
            applies: { _ in true },
            hasSavedHotspot: { _ in true },
            askCar: nil,
            savedHotspot: { _ in CarWiFiCredentials(networkName: "CarHotspot", password: "password123") },
            carIsHeard: { false })

        let controller = CastController(env)
        await controller.startDiscovery()

        // 1. 人不在车旁边点上次用的那一台 → 等 20 秒定位闹钟挂上后推进，以暂定 peer 失败为 `.carNotFound`。
        let beforeAsk = clock.scheduledCount
        await controller.castToLastReceiverJoiningItsHotspot()
        let armed = await clock.newTimer(since: beforeAsk, lasting: .seconds(20))
        XCTAssertTrue(armed, "挂上 20 秒等车机闹钟")
        clock.advance(by: .seconds(20))
        try await waitUntil("收场为未找到车机") {
            let snap = await controller.snapshot
            return snap.lastFailure?.reason == .carNotFound
        }

        let beforeDelete = await controller.snapshot
        XCTAssertEqual(
            beforeDelete.lastEnding?.peer.origin, DiscoveredPeer.Origin.bluetooth,
            "前提：失败挂在暂定 peer 上")
        let zh = CastPresentation(copy: .chineseSimplified)
        let homeBefore = zh.castHome(
            beforeDelete, receiverProtocol: Self.easyConn, manualProtocols: [],
            savedWiFi: [key: CarWiFiSummary(networkName: "CarHotspot", hasPassword: true)])
        let mergedBefore = zh.carsAtHome(
            BluetoothCarConnection.none, home: homeBefore, snapshot: beforeDelete)
        XCTAssertEqual(mergedBefore.card?.subtitle, "未找到车机", "前提：删前首页正展示未找到车机")

        // 2. 删除这台车机：快照里暂定失败一并清干净，展示层首页不再出现该车那一组或重试按钮。
        let deleted = await controller.deleteCar(receiverKey: key)
        XCTAssertTrue(deleted)

        let afterDelete = await controller.snapshot
        XCTAssertNil(afterDelete.lastReceiver)
        XCTAssertNil(afterDelete.lastEnding, "暂定蓝牙 peer 的失败结局必须一并清掉")
        XCTAssertNil(afterDelete.lastFailure)

        let homeAfter = zh.castHome(
            afterDelete, receiverProtocol: Self.easyConn, manualProtocols: [], savedWiFi: [:])
        let mergedAfter = zh.carsAtHome(
            BluetoothCarConnection.none, home: homeAfter, snapshot: afterDelete)
        XCTAssertNil(mergedAfter.card, "删掉之后首页不得再有该车那一组或重试")
        XCTAssertTrue(mergedAfter.rows.isEmpty, "未发现任何车机时首页列表为空")
        XCTAssertTrue(homeAfter.searching, "回到正常的搜索态")

        // 3. 之后这台车再次出现在局域网上：当作没用过的新车机，不因先前的 carNotFound 自动连上。
        sink.announce(Self.car)
        try await waitUntil("车机重新出现在列表里") {
            await controller.snapshot.receivers.rows.count == 1
        }
        for _ in 0..<40 { await Task.yield() }
        let reappeared = await controller.snapshot
        XCTAssertNil(reappeared.session, "删除后再出现不得自动连接")
        let firstRow = try XCTUnwrap(reappeared.receivers.rows.first)
        XCTAssertFalse(firstRow.isLastUsed, "当作没用过的新车机")

        // 用户手动点它仍能正常起连（接收端拒连后留下挂在真车机上的结果）。
        await controller.cast(to: firstRow)
        try await waitUntil("用户手动点删除后重新出现的车机有结果") {
            let snap = await controller.snapshot
            return snap.lastEnding != nil
        }
        let tapped = await controller.snapshot
        XCTAssertEqual(tapped.lastEnding?.peer.identity, "HU-0001")
    }

    /// 正用暂定蓝牙 peer 等车机（尚未在局域网上认出）时：车机页「删除此车机」灰掉带说明，控制器同样拒删。
    func testDeletingWhileWaitingOnProvisionalBluetoothPeerDisablesButtonAndIsRejected() async throws {
        let clock = VirtualClock()
        let store = InMemoryKeyValueStore()
        let wifi = InMemoryCarWiFiStore()
        let key = ReceiverInterfaceSize.key(for: Self.car)
        await wifi.save(networkName: "CarHotspot", password: "password123", for: key)
        ReceiverMemory(store: store).remember(Self.car)
        ReceiverMemory(store: store).rememberAddress(of: Self.car)

        let sink = QuietSink(id: Self.easyConn)
        let source = PassiveSource()
        var env = CastEnvironment(
            runtime: RuntimeEnv(
                clock: clock, random: DeterministicRandom(), fabric: InMemoryFabric()),
            sinks: [sink],
            sources: [SourceOption(id: source.id) { _ in source }],
            store: store,
            localAddresses: StaticAddresses([Self.atHome]))
        env.carWiFi = wifi
        env.allowsBluetoothCast = true
        env.hotspotFlow = HotspotFlow(
            applies: { _ in true },
            hasSavedHotspot: { _ in true },
            askCar: nil,
            savedHotspot: { _ in CarWiFiCredentials(networkName: "CarHotspot", password: "password123") },
            carIsHeard: { false })

        let controller = CastController(env)
        await controller.startDiscovery()

        let mark = clock.scheduledCount
        await controller.castToLastReceiverJoiningItsHotspot()
        let armed = await clock.newTimer(since: mark, lasting: .seconds(20))
        XCTAssertTrue(armed, "前提：挂上了等车机的 20 秒闹钟")

        let waiting = await controller.snapshot
        XCTAssertEqual(waiting.session?.peer.origin, .bluetooth, "前提：正在用暂定蓝牙 peer 等车机")

        let zh = CastPresentation(copy: .chineseSimplified)
        let row = zh.carDetails(forKey: key, in: waiting)?.row
        let management = try XCTUnwrap(zh.carManagement(about: row, in: waiting))
        XCTAssertFalse(management.canDelete, "正用暂定蓝牙 peer 连着时，车机页按钮必须灰掉")
        XCTAssertEqual(management.deleteDisabledNote, zh.copy.deleteCarWhileCasting)

        let deleted = await controller.deleteCar(receiverKey: key)
        XCTAssertFalse(deleted, "控制器必须拒删正在用暂定蓝牙 peer 连着的车机")
        let after = await controller.snapshot
        XCTAssertNotNil(after.lastReceiver, "拒删后上次车机保留")
        XCTAssertNotNil(after.session, "拒删后当前连接继续")
        let savedWiFi = await wifi.credentials(for: key)
        XCTAssertNotNil(savedWiFi, "拒删后热点密码保留")
    }

    /// 真的那一台车机（带稳定身份）连失败并排着自动重试时删除：一并清除 `lastEnding` 与自动重试，清单不再标为上次用的。
    func testDeletingAfterRealCarFailedClearsLastEndingAndAutoRetry() async throws {
        let clock = VirtualClock()
        let store = InMemoryKeyValueStore()
        let wifi = InMemoryCarWiFiStore()
        let key = ReceiverInterfaceSize.key(for: Self.car)
        await wifi.save(networkName: "CarHotspot", password: "password123", for: key)
        ReceiverMemory(store: store).remember(Self.car)
        ReceiverMemory(store: store).rememberAddress(of: Self.car)

        let sink = QuietSink(id: Self.easyConn)
        let source = PassiveSource()
        var env = CastEnvironment(
            runtime: RuntimeEnv(
                clock: clock, random: DeterministicRandom(), fabric: InMemoryFabric()),
            sinks: [sink],
            sources: [SourceOption(id: source.id) { _ in source }],
            store: store,
            localAddresses: StaticAddresses([Self.atHome]))
        env.carWiFi = wifi
        env.allowsBluetoothCast = true

        let controller = CastController(env)
        await controller.startDiscovery()

        sink.announce(Self.car)
        try await waitUntil("真的那一台连失败并留下 lastEnding") {
            let snap = await controller.snapshot
            return snap.lastFailure != nil && snap.session == nil
        }
        let before = await controller.snapshot
        XCTAssertEqual(before.lastEnding?.peer.identity, "HU-0001", "前提：失败挂在真的那一台上")
        XCTAssertNotNil(before.autoRetry, "前提：正排着自动重试")

        let deleted = await controller.deleteCar(receiverKey: key)
        XCTAssertTrue(deleted)
        let after = await controller.snapshot
        XCTAssertNil(after.lastEnding, "真的那一台留下的失败结局必须清掉")
        XCTAssertNil(after.autoRetry, "删除车机必须停掉自动重试")
        XCTAssertNil(after.lastReceiver)
        XCTAssertEqual(after.receivers.rows.first?.isLastUsed, false)

        let zh = CastPresentation(copy: .chineseSimplified)
        let homeAfter = zh.castHome(
            after, receiverProtocol: Self.easyConn, manualProtocols: [], savedWiFi: [:])
        let mergedAfter = zh.carsAtHome(BluetoothCarConnection.none, home: homeAfter, snapshot: after)
        XCTAssertNil(mergedAfter.card)
    }

    /// 蓝牙听得到车机、但在认出前因非 `carNotFound` 原因失败（挂在暂定蓝牙 peer 上）时删除：同样清干净。
    func testDeletingAfterBluetoothHeardProvisionalFailureClearsLastEndingAndHome() async throws {
        let clock = VirtualClock()
        let store = InMemoryKeyValueStore()
        let wifi = InMemoryCarWiFiStore()
        let key = ReceiverInterfaceSize.key(for: Self.car)
        await wifi.save(networkName: "CarHotspot", password: "password123", for: key)
        ReceiverMemory(store: store).remember(Self.car)
        ReceiverMemory(store: store).rememberAddress(of: Self.car)

        let sink = QuietSink(id: Self.easyConn)
        let source = PassiveSource()
        var env = CastEnvironment(
            runtime: RuntimeEnv(
                clock: clock, random: DeterministicRandom(), fabric: InMemoryFabric()),
            sinks: [sink],
            sources: [SourceOption(id: source.id) { _ in source }],
            store: store,
            localAddresses: StaticAddresses([Self.atHome]))
        env.carWiFi = wifi
        env.allowsBluetoothCast = true
        env.hotspotFlow = HotspotFlow(
            applies: { _ in true },
            hasSavedHotspot: { _ in true },
            askCar: nil,
            savedHotspot: { _ in CarWiFiCredentials(networkName: "CarHotspot", password: "password123") },
            carIsHeard: { true })

        let controller = CastController(env)
        await controller.startDiscovery()

        let mark = clock.scheduledCount
        await controller.castToLastReceiverJoiningItsHotspot()
        let armed = await clock.newTimer(since: mark, lasting: .seconds(20))
        XCTAssertTrue(armed)
        clock.advance(by: .seconds(20))
        try await waitUntil("挂在暂定蓝牙 peer 上的失败结局生成") {
            await controller.snapshot.lastFailure != nil
        }
        let before = await controller.snapshot
        XCTAssertEqual(before.lastEnding?.peer.origin, .bluetooth)
        XCTAssertNotEqual(before.lastFailure?.reason, .carNotFound)

        let deleted = await controller.deleteCar(receiverKey: key)
        XCTAssertTrue(deleted)
        let after = await controller.snapshot
        XCTAssertNil(after.lastEnding)
        let zh = CastPresentation(copy: .chineseSimplified)
        let homeAfter = zh.castHome(
            after, receiverProtocol: Self.easyConn, manualProtocols: [], savedWiFi: [:])
        let mergedAfter = zh.carsAtHome(BluetoothCarConnection.none, home: homeAfter, snapshot: after)
        XCTAssertNil(mergedAfter.card)
    }

    /// 异协议的暂定蓝牙 peer 不算本车：既不拦截删本车，也不会在删本车时被误清 `lastEnding`。
    func testProvisionalBluetoothPeerOfDifferentProtocolDoesNotMatchDeletedCar() async throws {
        let otherProtocol = SinkID("carplay.wifi")
        let keyA = ReceiverInterfaceSize.key(for: Self.car)
        let lastA = RememberedReceiver(sinkID: Self.easyConn.raw, identity: "HU-0001", name: "我的车")
        let sameProtoProvisional = DiscoveredPeer(
            id: "bluetooth", name: "我的车", sinkID: Self.easyConn, origin: .bluetooth)
        let otherProtoProvisional = DiscoveredPeer(
            id: "bluetooth", name: "别的协议车机", sinkID: otherProtocol, origin: .bluetooth)
        let sameProtoScanned = DiscoveredPeer(
            id: "192.168.43.8:10930", name: "扫描车机", sinkID: Self.easyConn, identity: nil, origin: .probed)

        XCTAssertTrue(CarDataRegistry.peer(sameProtoProvisional, belongsTo: keyA, lastReceiver: lastA))
        XCTAssertFalse(CarDataRegistry.peer(otherProtoProvisional, belongsTo: keyA, lastReceiver: lastA))
        XCTAssertFalse(CarDataRegistry.peer(sameProtoScanned, belongsTo: keyA, lastReceiver: lastA))

        // (1) 异协议暂定蓝牙 peer 正在等车机时：删甲车（easyconn）不被拦，异协议会话继续。
        do {
            let clock = VirtualClock()
            let store = InMemoryKeyValueStore()
            let wifi = InMemoryCarWiFiStore()
            await wifi.save(networkName: "CarHotspot", password: "password123", for: keyA)
            ReceiverMemory(store: store).remember(Self.car)
            CarAutoConnectStore(store: store).set(false, for: keyA)

            let sinkA = QuietSink(id: Self.easyConn)
            let sinkOther = QuietSink(id: otherProtocol)
            let source = PassiveSource()
            var env = CastEnvironment(
                runtime: RuntimeEnv(
                    clock: clock, random: DeterministicRandom(), fabric: InMemoryFabric()),
                sinks: [sinkA, sinkOther],
                sources: [SourceOption(id: source.id) { _ in source }],
                store: store,
                localAddresses: StaticAddresses([Self.atHome]))
            env.carWiFi = wifi
            env.allowsBluetoothCast = true

            let controller = CastController(env)
            await controller.startDiscovery()
            await controller.selectReceiverProtocol(otherProtocol)

            let mark = clock.scheduledCount
            await controller.castToCarHeardOverBluetooth(
                named: "别的协议车机",
                wifi: CarWiFiCredentials(networkName: "OtherCarHotspot", password: "password123"),
                via: otherProtocol)
            let armed = await clock.newTimer(since: mark, lasting: .seconds(20))
            XCTAssertTrue(armed)
            let waitingSnap = await controller.snapshot
            XCTAssertEqual(waitingSnap.session?.peer.sinkID, otherProtocol)

            let deleted = await controller.deleteCar(receiverKey: keyA)
            XCTAssertTrue(deleted, "异协议的暂定蓝牙 peer 正在连不应阻止删甲车")
            let after = await controller.snapshot
            XCTAssertNil(after.lastReceiver)
            XCTAssertEqual(after.session?.peer.sinkID, otherProtocol)
            await controller.stopCasting()
        }

        // (2) 异协议暂定蓝牙 peer 失败留下 lastEnding：删甲车（easyconn）时不应误清异协议的 lastEnding。
        do {
            let clock = VirtualClock()
            let store = InMemoryKeyValueStore()
            let wifi = InMemoryCarWiFiStore()
            await wifi.save(networkName: "CarHotspot", password: "password123", for: keyA)
            ReceiverMemory(store: store).remember(Self.car)
            CarAutoConnectStore(store: store).set(false, for: keyA)

            let sinkA = QuietSink(id: Self.easyConn)
            let sinkOther = QuietSink(id: otherProtocol)
            let source = PassiveSource()
            var env = CastEnvironment(
                runtime: RuntimeEnv(
                    clock: clock, random: DeterministicRandom(), fabric: InMemoryFabric()),
                sinks: [sinkA, sinkOther],
                sources: [SourceOption(id: source.id) { _ in source }],
                store: store,
                localAddresses: StaticAddresses([Self.atHome]))
            env.carWiFi = wifi
            env.allowsBluetoothCast = true

            let controller = CastController(env)
            await controller.startDiscovery()
            await controller.selectReceiverProtocol(otherProtocol)

            let mark = clock.scheduledCount
            await controller.castToCarHeardOverBluetooth(
                named: "别的协议车机",
                wifi: CarWiFiCredentials(networkName: "OtherCarHotspot", password: "password123"),
                via: otherProtocol)
            let armed = await clock.newTimer(since: mark, lasting: .seconds(20))
            XCTAssertTrue(armed)
            clock.advance(by: .seconds(20))
            try await waitUntil("异协议暂定蓝牙 peer 留下失败结局") {
                await controller.snapshot.lastEnding?.peer.sinkID == otherProtocol
            }
            let deleted = await controller.deleteCar(receiverKey: keyA)
            XCTAssertTrue(deleted, "异协议的暂定蓝牙 peer 失败结局不应阻止删甲车")
            let after = await controller.snapshot
            XCTAssertNil(after.lastReceiver)
            XCTAssertEqual(
                after.lastEnding?.peer.sinkID, otherProtocol,
                "异协议暂定蓝牙 peer 的 lastEnding 不得被误清")
        }
    }

    /// 同协议的另一台车机乙不算甲：删甲时正投着乙不拒删，乙留下的失败结局也不被清。
    func testSameProtocolOtherCarIsNotBlockedOrClearedWhenDeletingCarA() async throws {
        let carB = DiscoveredPeer(
            id: "192.168.43.9:10930", name: "乙车", sinkID: Self.easyConn, identity: "HU-0002")
        let keyA = ReceiverInterfaceSize.key(for: Self.car)

        // (1) 删甲时正投着同协议的乙车：车机页允许删，控制器允许删，乙车继续投屏。
        do {
            let clock = VirtualClock()
            let store = InMemoryKeyValueStore()
            let wifi = InMemoryCarWiFiStore()
            await wifi.save(networkName: "CarAHotspot", password: "password123", for: keyA)
            ReceiverMemory(store: store).remember(Self.car)
            CarAutoConnectStore(store: store).set(false, for: keyA)

            let sink = HoldingSink(id: Self.easyConn)
            let source = PassiveSource()
            var env = CastEnvironment(
                runtime: RuntimeEnv(
                    clock: clock, random: DeterministicRandom(), fabric: InMemoryFabric()),
                sinks: [sink],
                sources: [SourceOption(id: source.id) { _ in source }],
                store: store,
                localAddresses: StaticAddresses([Self.atHome]))
            env.carWiFi = wifi
            let controller = CastController(env)
            await controller.startDiscovery()

            sink.announce(carB)
            try await waitUntil("乙车出现在清单") {
                await controller.snapshot.receivers.rows.contains { $0.peer.identity == "HU-0002" }
            }
            let foundB = await controller.snapshot.receivers.rows.first { $0.peer.identity == "HU-0002" }
            let rowB = try XCTUnwrap(foundB)
            await controller.cast(to: rowB)
            try await waitUntil("正在连接/投屏乙车") {
                await controller.snapshot.session?.peer.identity == "HU-0002"
            }

            let snapWhileCastingB = await controller.snapshot
            let zh = CastPresentation(copy: .chineseSimplified)
            let rowA = zh.carDetails(forKey: keyA, in: snapWhileCastingB)?.row
            let managementA = try XCTUnwrap(zh.carManagement(about: rowA, in: snapWhileCastingB))
            XCTAssertTrue(managementA.canDelete, "正投着同协议乙车时，甲车车机页应允许删除")
            XCTAssertNil(managementA.deleteDisabledNote)

            let deletedA = await controller.deleteCar(receiverKey: keyA)
            XCTAssertTrue(deletedA, "正投着同协议乙车时删甲车不得被拒")
            let after = await controller.snapshot
            XCTAssertNil(after.lastReceiver, "甲车已删")
            XCTAssertEqual(after.session?.peer.identity, "HU-0002", "乙车投屏不受影响")
            await controller.stopCasting()
        }

        // (2) 乙车留下失败结局后删甲车：乙车的 `lastEnding` 必须保留。
        do {
            let clock = VirtualClock()
            let store = InMemoryKeyValueStore()
            let wifi = InMemoryCarWiFiStore()
            await wifi.save(networkName: "CarAHotspot", password: "password123", for: keyA)
            ReceiverMemory(store: store).remember(Self.car)
            CarAutoConnectStore(store: store).set(false, for: keyA)

            let sink = QuietSink(id: Self.easyConn)
            let source = PassiveSource()
            var env = CastEnvironment(
                runtime: RuntimeEnv(
                    clock: clock, random: DeterministicRandom(), fabric: InMemoryFabric()),
                sinks: [sink],
                sources: [SourceOption(id: source.id) { _ in source }],
                store: store,
                localAddresses: StaticAddresses([Self.atHome]))
            env.carWiFi = wifi
            let controller = CastController(env)
            await controller.startDiscovery()

            sink.announce(carB)
            try await waitUntil("乙车出现在清单") {
                await controller.snapshot.receivers.rows.contains { $0.peer.identity == "HU-0002" }
            }
            let foundB = await controller.snapshot.receivers.rows.first { $0.peer.identity == "HU-0002" }
            let rowB = try XCTUnwrap(foundB)
            await controller.cast(to: rowB)
            try await waitUntil("乙车失败留下 lastEnding") {
                await controller.snapshot.lastEnding?.peer.identity == "HU-0002"
            }

            let deletedA = await controller.deleteCar(receiverKey: keyA)
            XCTAssertTrue(deletedA)
            let after = await controller.snapshot
            XCTAssertNil(after.lastReceiver, "甲车已删")
            XCTAssertEqual(after.lastEnding?.peer.identity, "HU-0002", "同协议乙车留下的失败结局不得被清")
        }
    }
}

private final class HoldingSink: ProjectionSink, @unchecked Sendable {
    let id: SinkID
    let capabilities = SinkCapabilities(
        codecs: [.h264], maxWidth: 1920, maxHeight: 720, maxFPS: 60, wantsAudio: true, sendsInput: true)
    private let lock = NSLock()
    private var listener: AsyncStream<DiscoveredPeer>.Continuation?

    init(id: SinkID) { self.id = id }

    func discover(env: RuntimeEnv) -> AsyncStream<DiscoveredPeer> {
        AsyncStream { cont in
            self.lock.withLock { self.listener = cont }
        }
    }

    func announce(_ peer: DiscoveredPeer) {
        let listener = lock.withLock { self.listener }
        listener?.yield(peer)
    }

    func connect(to peer: DiscoveredPeer, env: RuntimeEnv) async throws -> any SinkSession {
        try await Task.sleep(for: .seconds(10))
        return HoldingSinkSession(peer: peer)
    }
}

private actor HoldingSinkSession: SinkSession {
    nonisolated let peer: DiscoveredPeer
    nonisolated let negotiated: NegotiatedFormat
    nonisolated let inputEvents: AsyncStream<InputEvent>
    private let inputContinuation: AsyncStream<InputEvent>.Continuation

    init(peer: DiscoveredPeer) {
        self.peer = peer
        self.negotiated = NegotiatedFormat(
            width: 1920, height: 720, fps: 60, videoCodec: .h264, hasAudio: true)
        let (stream, cont) = AsyncStream.makeStream(of: InputEvent.self)
        self.inputEvents = stream
        self.inputContinuation = cont
    }

    func send(_ frame: MediaFrame) async throws {}
    func teardown() async { await close() }
    func close() async { inputContinuation.finish() }
}

private final class QuietSink: ProjectionSink, @unchecked Sendable {
    let id: SinkID
    let capabilities = SinkCapabilities(
        codecs: [.h264], maxWidth: 1920, maxHeight: 720, maxFPS: 60, wantsAudio: true, sendsInput: true)
    private let lock = NSLock()
    private var listener: AsyncStream<DiscoveredPeer>.Continuation?

    init(id: SinkID) { self.id = id }

    func discover(env: RuntimeEnv) -> AsyncStream<DiscoveredPeer> {
        AsyncStream { cont in
            self.lock.withLock { self.listener = cont }
        }
    }

    func announce(_ peer: DiscoveredPeer) {
        let listener = lock.withLock { self.listener }
        listener?.yield(peer)
    }

    func connect(to peer: DiscoveredPeer, env: RuntimeEnv) async throws -> any SinkSession {
        throw TransportError.refused
    }
}

private final class PassiveSource: ProjectionSource, @unchecked Sendable {
    let id = SourceID("carplay.same-device")
    let capabilities = SourceCapabilities(
        codecs: [.h264], maxWidth: 1920, maxHeight: 1080, maxFPS: 60, providesAudio: true)
    var holdsSinkUntilWiFiReady: Bool { true }

    func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
        AsyncStream { _ in }
    }

    func inject(_ event: InputEvent) async {}
    func stop() async {}
}

private struct StaticAddresses: LocalAddressProvider {
    let list: [LocalAddress]
    init(_ list: [LocalAddress]) { self.list = list }
    func currentAddresses() -> [LocalAddress] { list }
}
