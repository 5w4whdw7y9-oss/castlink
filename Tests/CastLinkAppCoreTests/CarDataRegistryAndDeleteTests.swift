import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CastLinkAppCore

/// 一台车机的整组数据（`CarDataRegistry`）、每车自动连接开关与「删除此车机」。
final class CarDataRegistryAndDeleteTests: XCTestCase {
    private static let easyConn = SinkID("easyconn.reverse")
    private static let carA = DiscoveredPeer(
        id: "192.168.43.2:10930", name: "车机 A", sinkID: easyConn, identity: "HU-CAR-A")
    private static let carB = DiscoveredPeer(
        id: "192.168.43.3:10930", name: "车机 B", sinkID: easyConn, identity: "HU-CAR-B")

    /// 往 `CarDataRegistry.Slot.allCases` 的全部槽位写入数据，走唯一删除入口后逐样核空；
    /// 以后若新增按车机存储的数据项而漏接进删除，此用例必红。另一台车机的数据不受影响。
    func testDeletingACarClearsEveryPerCarSlotInCarDataRegistry() async throws {
        let store = InMemoryKeyValueStore()
        let wifi = InMemoryCarWiFiStore()
        let keyA = ReceiverInterfaceSize.key(for: Self.carA)
        let keyB = ReceiverInterfaceSize.key(for: Self.carB)

        // 写满车机 A 的全部槽位。
        let memory = ReceiverMemory(store: store)
        memory.remember(Self.carA)
        memory.rememberAddress(of: Self.carA)
        memory.rememberFormat(.hd1080p30, of: Self.carA)
        InterfaceSizeStore(store: store).setChoice(.dotsPerInch(120), for: Self.carA)
        InterfaceSizeStore(store: store).rememberPixels(width: 1920, height: 720, of: Self.carA)
        ReceiverMicrophoneStore(store: store).remember(false, of: Self.carA)
        CarAutoConnectStore(store: store).set(false, for: keyA)
        RememberedCars(store: store).used(Self.carA, at: Date(timeIntervalSince1970: 1_800_000_000))
        let marks = try JSONEncoder().encode(BluetoothCarMarks(advertisement: "advA", device: "devA"))
        store.set(marks, forKey: BluetoothCarConnector.marksKeyPrefix + keyA)
        await wifi.save(networkName: "CarA-WiFi", password: "passwordA", for: keyA)

        // 同时给车机 B 也写入几项，确认只删车机 A、不误伤车机 B。
        memory.rememberFormat(.hd1080p30, of: Self.carB)
        InterfaceSizeStore(store: store).setChoice(.dotsPerInch(180), for: Self.carB)
        CarAutoConnectStore(store: store).set(false, for: keyB)
        store.set(marks, forKey: BluetoothCarConnector.marksKeyPrefix + keyB)
        await wifi.save(networkName: "CarB-WiFi", password: "passwordB", for: keyB)

        let registry = CarDataRegistry(store: store, carWiFi: wifi)
        let beforeA = await registry.storedSlots(for: keyA)
        XCTAssertEqual(beforeA, Set(CarDataRegistry.Slot.allCases), "前提：全部槽位都已写入数据")

        await registry.delete(receiverKey: keyA)

        let afterA = await registry.storedSlots(for: keyA)
        XCTAssertEqual(afterA, [], "删除后全部槽位必须逐样为空")
        let credA = await wifi.credentials(for: keyA)
        XCTAssertNil(credA, "钥匙串热点密码必须一并删除")
        XCTAssertNil(store.data(forKey: BluetoothCarConnector.marksKeyPrefix + keyA), "蓝牙身份摘要必须删除")
        XCTAssertEqual(memory.recentAddresses(for: Self.easyConn), [], "对应协议最近端点一并清掉")

        // 车机 B 完好无损。
        let credB = await wifi.credentials(for: keyB)
        XCTAssertEqual(credB?.networkName, "CarB-WiFi")
        XCTAssertEqual(InterfaceSizeStore(store: store).choice(for: Self.carB), .dotsPerInch(180))
        XCTAssertFalse(CarAutoConnectStore(store: store).isEnabled(for: keyB))
        XCTAssertNotNil(store.data(forKey: BluetoothCarConnector.marksKeyPrefix + keyB))
    }

    /// 每台车机的自动连接开关默认开；关掉后该车机出现时不自动投（记 `cast.auto.skipped why=disabled`），
    /// 手动开始仍照常投，重开控制器持久化生效。
    func testCarAutoConnectSwitchDefaultsOnAndDisablingStopsAutomaticConnection() async throws {
        let store = InMemoryKeyValueStore()
        let notes = RecordingNotes()
        let sink = HeldSink()
        let peer = HeldSink.peer
        let source = TestScreenSource(capture: SyntheticScreenCapture())
        let env = CastEnvironment(
            runtime: RuntimeEnv(
                clock: VirtualClock(), random: DeterministicRandom(), fabric: InMemoryFabric(),
                videoEncoders: SyntheticVideoEncoderFactory(), notes: notes),
            sinks: [sink], sources: [SourceOption(id: source.id) { _ in source }], store: store)
        ReceiverMemory(store: store).remember(peer)

        let key = ReceiverInterfaceSize.key(for: peer)
        let controller = CastController(env)
        let initial = await controller.snapshot
        XCTAssertTrue(initial.autoConnects(for: key), "默认开")

        await controller.setCarAutoConnect(false, for: key)
        let afterOff = await controller.snapshot
        XCTAssertFalse(afterOff.autoConnects(for: key))

        // 重启控制器后仍然关着，车机出现时不自动连接。
        let restarted = CastController(env)
        await restarted.startDiscovery()
        try await waitUntil("车机出现在列表里") { await restarted.snapshot.receivers.rows.count == 1 }
        for _ in 0..<40 { await Task.yield() }
        let snap = await restarted.snapshot
        XCTAssertNil(snap.session, "关掉该车机自动连接后出现时不自动投")
        XCTAssertEqual(
            notes.notes(about: "cast.auto.skipped").last?["why"], "disabled", "记一笔因开关关闭跳过自动连接")

        // 手动开始仍然照常投。
        sink.holdConnects()
        defer { sink.releaseConnects() }
        let row: ReceiverRow = try XCTUnwrap(snap.receivers.rows.first)
        await restarted.cast(to: row)
        try await waitUntil("手动开始照常投") { await restarted.snapshot.session != nil }
        await restarted.stopCasting()
    }

    /// 经控制器删除车机：正连着、正投着两种时候都不给删（返回 false 且全部槽位与钥匙串凭据完好）；
    /// 停投后删除返回 true，一次清掉全部槽位（含钥匙串热点密码）并通知界面刷新 Wi‑Fi。
    func testDeleteCarThroughControllerClearsAllStoredDataAndRefusesWhileCasting() async throws {
        let store = InMemoryKeyValueStore()
        let wifi = InMemoryCarWiFiStore()
        let notes = RecordingNotes()
        let sink = HeldSink()
        let peer = HeldSink.peer
        let capture = SyntheticScreenCapture()
        let source = TestScreenSource(capture: capture)
        var env = CastEnvironment(
            runtime: RuntimeEnv(
                clock: VirtualClock(), random: DeterministicRandom(), fabric: InMemoryFabric(),
                videoEncoders: SyntheticVideoEncoderFactory(), notes: notes),
            sinks: [sink], sources: [SourceOption(id: source.id) { _ in source }], store: store)
        env.carWiFi = wifi

        let key = ReceiverInterfaceSize.key(for: peer)
        let registry = CarDataRegistry(store: store, carWiFi: wifi)
        let memory = ReceiverMemory(store: store)
        memory.remember(peer)
        memory.rememberAddress(of: peer)
        memory.rememberFormat(.hd1080p30, of: peer)
        InterfaceSizeStore(store: store).setChoice(.dotsPerInch(120), for: peer)
        InterfaceSizeStore(store: store).rememberPixels(width: 1920, height: 720, of: peer)
        ReceiverMicrophoneStore(store: store).remember(false, of: peer)
        CarAutoConnectStore(store: store).set(false, for: key)
        RememberedCars(store: store).used(peer, at: Date(timeIntervalSince1970: 1_800_000_000))
        let marks = try JSONEncoder().encode(BluetoothCarMarks(advertisement: "adv1", device: "dev1"))
        store.set(marks, forKey: BluetoothCarConnector.marksKeyPrefix + key)
        await wifi.save(networkName: "CarA-Hotspot", password: "secretpassword", for: key)

        let controller = CastController(env)
        await controller.startDiscovery()
        try await waitUntil("车机出现") { await controller.snapshot.receivers.rows.count == 1 }
        let firstRow = await controller.snapshot.receivers.rows.first
        let row: ReceiverRow = try XCTUnwrap(firstRow)

        // 1. 正连着这一台（连接被按住）：拒绝删除，全部槽位完好。
        sink.holdConnects()
        defer { sink.releaseConnects() }
        await controller.cast(to: row)
        try await waitUntil("进入正在连接") {
            await controller.snapshot.session?.phase == .connecting && sink.connectsBegun == 1
        }
        let slotsBeforeConnectingDelete = await registry.storedSlots(for: key)
        XCTAssertEqual(slotsBeforeConnectingDelete, Set(CarDataRegistry.Slot.allCases), "前提：全部槽位都有数据")

        let refusedWhileConnecting = await controller.deleteCar(receiverKey: key)
        XCTAssertFalse(refusedWhileConnecting, "正连着这一台时不给删")
        let slotsAfterConnectingDelete = await registry.storedSlots(for: key)
        XCTAssertEqual(slotsAfterConnectingDelete, Set(CarDataRegistry.Slot.allCases), "正连着拒删后全部槽位完好")
        let credWhileConnecting = await wifi.credentials(for: key)
        XCTAssertEqual(credWhileConnecting?.networkName, "CarA-Hotspot")

        // 2. 正投着这一台（放行连接并送出画面，会话稳稳活着）：拒绝删除，全部槽位完好。
        sink.releaseConnects()
        capture.emit(ptsNanos: 0)
        try await waitUntil("进入正在投屏并收到画面") {
            guard case .streaming? = await controller.snapshot.session?.phase else { return false }
            return sink.videoFrames(inSession: 1).count >= 1
        }
        let slotsBeforeStreamingDelete = await registry.storedSlots(for: key)
        XCTAssertEqual(slotsBeforeStreamingDelete, Set(CarDataRegistry.Slot.allCases), "前提：正投着时全部槽位都有数据")

        let refusedWhileStreaming = await controller.deleteCar(receiverKey: key)
        XCTAssertFalse(refusedWhileStreaming, "正投着这一台时不给删")
        let slotsAfterStreamingDelete = await registry.storedSlots(for: key)
        XCTAssertEqual(slotsAfterStreamingDelete, Set(CarDataRegistry.Slot.allCases), "正投着拒删后全部槽位完好")
        let credWhileStreaming = await wifi.credentials(for: key)
        XCTAssertEqual(credWhileStreaming?.networkName, "CarA-Hotspot")
        XCTAssertEqual(notes.notes(about: "car.deleted").count, 0, "拒删时不记删除")

        // 3. 停投后删除：全部清空，carWiFiSaves 递增，记 car.deleted。
        await controller.stopCasting()
        let savesBefore = await controller.snapshot.carWiFiSaves
        let deleted = await controller.deleteCar(receiverKey: key)
        XCTAssertTrue(deleted)

        let after = await controller.snapshot
        XCTAssertNil(after.lastReceiver)
        XCTAssertNil(after.lastReceiverEndpoint)
        XCTAssertEqual(after.interfaceSizes[key], nil)
        XCTAssertEqual(after.carWiFiSaves, savesBefore + 1)
        let remaining = await registry.storedSlots(for: key)
        XCTAssertEqual(remaining, [])
        let credAfter = await wifi.credentials(for: key)
        XCTAssertNil(credAfter)
        XCTAssertEqual(notes.notes(about: "car.deleted").count, 1)

        // 删的是存着的东西；车机还在网络上，清单里照样有它，只是不再算上次用的那一台——确认框因此不说
        // 「从首页移除」。
        let stillListed = try XCTUnwrap(after.receivers.rows.first { $0.peer.identity == peer.identity })
        XCTAssertFalse(stillListed.isLastUsed)
    }
}
