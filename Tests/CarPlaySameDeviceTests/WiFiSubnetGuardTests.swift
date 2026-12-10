import CarPlayCrypto
import CarPlayLoopback
import CarPlaySameDevice
import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import CastLinkPresentation
import EasyConnSink
import Foundation
import XCTest

@testable import Simulation

/// 网段护栏与 `en0 == nil` 免空发全链回归：
/// 1. 覆盖完整网段放行/拦截矩阵（同网段全放行、异网段全拦且零 0x4301、未记/离线全放行、蓝牙一键放行）；
/// 2. 全链验证 `CastController` → `CarPlaySameDeviceSource` → `CastPresentation` 拦下时出 `.wifiNameMismatch` + 改热点入口，
/// 且重新保存热点（`carWiFiSaved`）清掉旧网段记忆、连成后更新为新网段；
/// 3. 验证非蓝牙模式踢断 Wi‑Fi 等回网期间（`en0 == nil`）跳过 3/6/9 s 空发 `0x4301`，回网后立刻补发 `reassoc=returned`。
final class WiFiSubnetGuardTests: XCTestCase {
    private static let carAddress = "192.168.43.1"

    func testSubnetStorePrivacyNormalizationAndLifecycle() {
        let kv = InMemoryKeyValueStore()
        let store = CarPlayLastReportedWiFiStore(store: kv)

        XCTAssertEqual(CarPlayLastReportedWiFiStore.ipv4SubnetPrefix(of: "192.168.43.65"), "192.168.43")
        XCTAssertEqual(CarPlayLastReportedWiFiStore.ipv4SubnetPrefix(of: "10.0.12.9"), "10.0.12")
        XCTAssertNil(CarPlayLastReportedWiFiStore.ipv4SubnetPrefix(of: "127.0.0.1"))
        XCTAssertNil(CarPlayLastReportedWiFiStore.ipv4SubnetPrefix(of: "169.254.10.20"))
        XCTAssertNil(CarPlayLastReportedWiFiStore.ipv4SubnetPrefix(of: "0.0.0.0"))
        XCTAssertNil(CarPlayLastReportedWiFiStore.ipv4SubnetPrefix(of: "fe80::1"))
        XCTAssertNil(CarPlayLastReportedWiFiStore.ipv4SubnetPrefix(of: "not-an-ip"))

        store.rememberSubnet("192.168.1.50", for: "HomeSecretSSID")
        XCTAssertEqual(store.rememberedSubnet(for: "HomeSecretSSID"), "192.168.1")
        // 持久化键里不得出现明文 SSID。
        if let raw = kv.data(forKey: CarPlayLastReportedWiFiStore.defaultSubnetsKey),
            let text = String(data: raw, encoding: .utf8)
        {
            XCTAssertFalse(text.contains("HomeSecretSSID"))
        } else {
            XCTFail("应持久化网段映射")
        }

        // 每次连成可更新网段，重新保存热点则清掉旧网段。
        store.rememberSubnet("192.168.43.65", for: "HomeSecretSSID")
        XCTAssertEqual(store.rememberedSubnet(for: "HomeSecretSSID"), "192.168.43")
        store.forgetSubnet(for: "HomeSecretSSID")
        XCTAssertNil(store.rememberedSubnet(for: "HomeSecretSSID"))
    }

    func testRealLog66RequestMatrixBlocksOnlyExplicitSubnetMismatchAndExemptsBluetooth() async throws {
        let kv = InMemoryKeyValueStore()
        let wifiStore = CarPlayLastReportedWiFiStore(store: kv)
        wifiStore.rememberSubnet("192.168.1.50", for: "Home-5G")
        wifiStore.rememberSubnet("192.168.43.65", for: "Car-AP")

        let clock = VirtualClock()
        let signer = SubnetGuardAuthSigner()

        func probe(
            ssid: String, currentIP: String?, joinsWiFiFirst: Bool = false,
            receiverIsOnCurrentWiFi: Bool = false, usesPersonalHotspot: Bool = false
        ) async throws -> (blocked: Bool, transportStarts: Int, notes: [DiagnosticNote]) {
            let notes = SubnetGuardNotes()
            let transport = SubnetGuardCountingTransport()
            let wifi = try IAP2WiFiParameters(ssid: ssid, password: "secretpass", channel: 36)
            let timings = IAP2SameDeviceActivator.Timings.forSameDevice(
                autoReassociate: true, joinsWiFiFirst: joinsWiFiFirst,
                receiverIsOnCurrentWiFi: receiverIsOnCurrentWiFi)
            let activator = IAP2SameDeviceActivator(
                transport: transport,
                signer: signer,
                localAddress: "127.0.0.1",
                wifi: wifi,
                clock: clock,
                timings: timings,
                currentWiFiAddress: { currentIP },
                lastReportedWiFi: wifiStore,
                notes: notes)
            let handle = try await activator.activateIAP2(
                request: SameDeviceActivationRequest(
                    deviceName: "CastLink", deviceID: "AA:BB:CC:DD:EE:FF", controlPort: 7000,
                    prefer: .hd1080p30, usesPersonalHotspot: usesPersonalHotspot))
            let blocked = handle.endingBeforeFirstPicture == .wifiNameMismatch
            if blocked {
                XCTAssertFalse(activator.expectsWiFiReassociateAtStart, "将直接拒发时不得预挂起接收端")
            }
            await handle.deactivate()
            let starts = await transport.startCount
            return (blocked, starts, notes.snapshot())
        }

        // 1. 53 次同网段请求：0 次误拦。
        for index in 0..<53 {
            let ssid = index.isMultiple(of: 2) ? "Home-5G" : "Car-AP"
            let ip = index.isMultiple(of: 2) ? "192.168.1.\(10 + index)" : "192.168.43.\(10 + index)"
            let res = try await probe(ssid: ssid, currentIP: ip)
            XCTAssertFalse(res.blocked, "同网段不应被拦：index=\(index)")
            XCTAssertEqual(res.transportStarts, 1)
        }

        // 2. 2 次明确跨网段（模拟携带家庭网络名位于车机网段）：2/2 全拦且零 transport.start。
        for (idx, wrongIP) in ["192.168.43.65", "192.168.42.88"].enumerated() {
            let res = try await probe(ssid: "Home-5G", currentIP: wrongIP)
            XCTAssertTrue(res.blocked, "明确跨网段必须拦截：case=\(idx)")
            XCTAssertEqual(res.transportStarts, 0, "拦下时不得起 iAP2 通道或发 0x4301")
            let expectedCurrent = idx == 0 ? "192.168.43.0/24" : "192.168.42.0/24"
            XCTAssertTrue(
                res.notes.contains {
                    $0.topic == "carplay.iap2.wifi_subnet_mismatch"
                        && $0["current"] == expectedCurrent
                        && $0["remembered"] == "192.168.1.0/24"
                })
        }

        // 3. 11 次判不了（未记过的 SSID / 手机没在 Wi‑Fi 上 / 链路本地地址）：全部照旧放行。
        let unknowns: [(String, String?)] = [
            ("never_seen_1", "192.168.43.65"),
            ("never_seen_2", "192.168.1.20"),
            ("never_seen_3", "10.0.0.5"),
            ("Home-5G", nil),
            ("Car-AP", nil),
            ("Home-5G", nil),
            ("Car-AP", nil),
            ("Home-5G", "169.254.1.2"),
            ("Car-AP", "127.0.0.1"),
            ("never_seen_4", nil),
            ("never_seen_5", "192.168.50.10"),
        ]
        XCTAssertEqual(unknowns.count, 11)
        for (ssid, ip) in unknowns {
            let res = try await probe(ssid: ssid, currentIP: ip)
            XCTAssertFalse(res.blocked, "未记过/离线/非有效局域网 IPv4 必须放行")
            XCTAssertEqual(res.transportStarts, 1)
        }

        // 4. 蓝牙一键开投（joinsWiFiFirst = true）：允许从家网切到车机热点，不得拦截。
        let bt = try await probe(ssid: "Car-AP", currentIP: "192.168.1.50", joinsWiFiFirst: true)
        XCTAssertFalse(bt.blocked, "蓝牙一键先连网不得被网段护栏拦下")
        XCTAssertEqual(bt.transportStarts, 1)

        // 5. 安卓车机热点换 DHCP 网段（192.168.43 → 192.168.49），车机就在当前网段被发现
        // （receiverIsOnCurrentWiFi = true）：不拦，连成后更新为新网段。
        let rotatedCar = try await probe(
            ssid: "Car-AP", currentIP: "192.168.49.65", receiverIsOnCurrentWiFi: true)
        XCTAssertFalse(rotatedCar.blocked, "接收端就在手机当前网段上时不得误拦（安卓车机热点会换段）")
        XCTAssertEqual(rotatedCar.transportStarts, 1)
    }

    func testReceiverOnCurrentWiFiExemptsRotatedCarHotspotAndUpdatesSubnetOnConnect() async throws {
        let kv = InMemoryKeyValueStore()
        let wifiStore = CarPlayLastReportedWiFiStore(store: kv)
        wifiStore.rememberSubnet("192.168.43.65", for: "Car-AP")

        let clock = VirtualClock()
        let notes = SubnetGuardNotes()
        let transport = SubnetGuardIAP2Host()
        let wifi = try IAP2WiFiParameters(ssid: "Car-AP", password: "carpassword", channel: 36)
        let timings = IAP2SameDeviceActivator.Timings.forSameDevice(
            autoReassociate: true, joinsWiFiFirst: false, receiverIsOnCurrentWiFi: true)

        let activator = IAP2SameDeviceActivator(
            transport: transport,
            signer: SubnetGuardAuthSigner(),
            localAddress: "127.0.0.1",
            wifi: wifi,
            clock: clock,
            timings: timings,
            currentWiFiAddress: { "192.168.49.65" },
            lastReportedWiFi: wifiStore,
            notes: notes)
        let beforeStart = clock.scheduledCount
        let handle = try await activator.activateIAP2(
            request: SameDeviceActivationRequest(
                deviceName: "CastLink", deviceID: "AA:BB:CC:DD:EE:FF", controlPort: 7000,
                prefer: .hd1080p30))
        XCTAssertNil(handle.endingBeforeFirstPicture, "接收端在当前网段时应豁免网段护栏")
        let synArmed = await clock.newTimer(since: beforeStart, lasting: .milliseconds(100))
        XCTAssertTrue(synArmed)
        clock.advance(by: .milliseconds(100))
        let requested = await waitUntil { await transport.startSessionCount >= 1 }
        XCTAssertTrue(requested, "豁免后应正常发出 0x4301")

        // 控制口接入后才更新记忆网段为 192.168.49（若误填别网导致失败，不污染原网段记忆）。
        XCTAssertEqual(wifiStore.rememberedSubnet(for: "Car-AP"), "192.168.43")
        await handle.notifyControlAccepted()
        XCTAssertEqual(wifiStore.rememberedSubnet(for: "Car-AP"), "192.168.49")
        await handle.deactivate()
    }

    func testControllerBlocksMismatchedSubnetAndResavingHotspotClearsAndRefreshesMemory() async throws {
        let clock = VirtualClock()
        let fabric = InMemoryFabric(clock: clock)
        let directory = InMemoryServiceDirectory()
        let notes = SubnetGuardNotes()
        let kv = InMemoryKeyValueStore()
        let wifiStore = CarPlayLastReportedWiFiStore(store: kv)
        wifiStore.rememberSubnet("192.168.1.50", for: "Home-5G")

        let car = VirtualEasyConnCar(
            inviteEndpoint: TransportEndpoint(host: Self.carAddress, port: 10930),
            width: 1904, height: 672, pullCount: 50,
            reconnectable: true, tearDownAllOnDrop: true)
        car.start(
            env: RuntimeEnv(
                clock: clock, random: DeterministicRandom(seed: 2), fabric: fabric.host(Self.carAddress)))

        let accessory = CarPlayCrypto.generateEd25519()
        let controllerKey = CarPlayCrypto.generateEd25519()
        let controllerID = Data("iphone-subnet-guard".utf8)
        let iap2Host = SubnetGuardIAP2Host()
        let carWiFi = try IAP2WiFiParameters(ssid: "Home-5G", password: "homepassword", channel: 36)
        let config = CarPlaySameDeviceConfig(
            deviceName: "CastLink-SubnetGuard",
            accessoryLTSK: accessory.privateKey,
            accessoryLTPK: accessory.publicKey,
            knownControllers: [controllerID: controllerKey.publicKey])

        let makeSource: @Sendable () -> any ProjectionSource = {
            CarPlaySameDeviceSource.liveIAP2(
                identityStore: SubnetGuardIdentityStore(),
                transport: iap2Host,
                signer: SubnetGuardAuthSigner(),
                localAddress: "127.0.0.1",
                wifi: carWiFi,
                clock: clock,
                timings: IAP2SameDeviceActivator.Timings.forSameDevice(
                    autoReassociate: true, joinsWiFiFirst: false, receiverIsOnCurrentWiFi: false),
                currentWiFiAddress: { "192.168.43.65" },
                lastReportedWiFi: wifiStore,
                config: config,
                notes: notes)
        }

        let sink = EasyConnReverseSink(audioCushion: nil)
        let runtime = RuntimeEnv(
            clock: clock, random: DeterministicRandom(seed: 1),
            fabric: fabric,
            serviceBrowser: directory, serviceAdvertiser: directory,
            notes: notes)
        var env = CastEnvironment(
            runtime: runtime,
            sinks: [sink],
            sources: [SourceOption(id: SourceID("carplay.same-device")) { makeSource() }],
            store: kv,
            localAddresses: SubnetGuardLocalAddresses(address: "192.168.43.65"))
        env.onCarWiFiSaved = { _, networkName in
            wifiStore.forgetSubnet(for: networkName)
        }
        let controller = CastController(env)

        await controller.startDiscovery()
        directory.publish(
            ServiceInstance(
                id: ServiceInstanceID(name: "EasyConn", type: ServiceType("_EasyConn._tcp")),
                addresses: [Self.carAddress], port: 49850,
                txt: ["ec_name": "测试车机", "port": "10930", "huid": "HU-SUBNET-1"]))
        let foundCar = await waitUntil { await controller.snapshot.receivers.rows.count == 1 }
        XCTAssertTrue(foundCar)
        let carRowOpt = await controller.snapshot.receivers.rows.first
        let carRow = try XCTUnwrap(carRowOpt)

        let saved = ReceiverMemory(store: kv)
        saved.rememberFormat(
            NegotiatedFormat(width: 1904, height: 672, fps: 60, videoCodec: .h264, hasAudio: true),
            of: carRow.peer)

        // 1. 手机在 192.168.43.65，却带着上次连成在 192.168.1 的 Home-5G → 当场拦下，零 0x4301。
        await controller.cast(to: carRow)
        let failed = await waitUntil { await controller.snapshot.lastFailure != nil }
        XCTAssertTrue(failed)
        let snap1 = await controller.snapshot
        XCTAssertEqual(snap1.lastFailure?.reason, .wifiNameMismatch)
        let startRequestsBefore = await iap2Host.startSessionCount
        XCTAssertEqual(startRequestsBefore, 0, "网段不匹配时绝不能发出 0x4301")
        XCTAssertTrue(
            notes.snapshot().contains {
                $0.topic == "carplay.iap2.wifi_subnet_mismatch"
                    && $0["current"] == "192.168.43.0/24"
                    && $0["remembered"] == "192.168.1.0/24"
            })

        let zh = CastPresentation(copy: .chineseSimplified)
        let row1 = zh.castHome(snap1, receiverProtocol: SinkID("easyconn.reverse")).rows.first
        XCTAssertEqual(row1?.action, .setWiFi)
        let detail1 = zh.castDetail(snap1, history: nil, receiver: carRow)
        XCTAssertTrue(detail1.explanation?.contains("手机当前连接的并非此车机保存的网络") == true)

        // 2. 用户在热点表单重新保存 Home-5G（热点换了网段）→ 清掉旧网段记忆，重试即可正常发起并更新为 192.168.43。
        await controller.carWiFiSaved(
            for: CastPresentation.wifiKey(for: carRow.peer), networkName: "Home-5G")
        XCTAssertNil(wifiStore.rememberedSubnet(for: "Home-5G"))

        let beforeRetry = clock.scheduledCount
        await controller.cast(to: carRow)
        let iap2Started = await waitUntil {
            notes.snapshot().contains { $0.topic == "carplay.iap2.started" }
        }
        XCTAssertTrue(iap2Started)
        let synArmed = await clock.newTimer(since: beforeRetry, lasting: .milliseconds(100))
        XCTAssertTrue(synArmed)
        clock.advance(by: .milliseconds(100))
        let sentRequest = await waitUntil { await iap2Host.startSessionCount >= 1 }
        XCTAssertTrue(sentRequest)

        let opened = try await VirtualCarPlayPhone.open(
            env: runtime, controlEndpoint: config.controlEndpoint, host: "carplay-receiver",
            controllerID: controllerID, controllerLTSK: controllerKey.privateKey,
            accessoryLTPK: accessory.publicKey, streamConnectionID: 401, wantsAudio: false,
            order: .observed, answersCommands: true
        ) { _ in }
        let updatedSubnet = await waitUntil { wifiStore.rememberedSubnet(for: "Home-5G") == "192.168.43" }
        XCTAssertTrue(updatedSubnet, "连成后应更新该 SSID 的记忆网段为 192.168.43")

        opened.eventTask?.cancel()
        await opened.event?.close()
        await opened.control.close()
        await controller.stopCasting()
    }

    func testOfflineReassociateSkipsEmptyRetriesAndResendsImmediatelyOnWiFiReturn() async throws {
        let clock = VirtualClock()
        let notes = SubnetGuardNotes()
        let transport = SubnetGuardIAP2Host()
        let signer = SubnetGuardAuthSigner()
        let wifiIP = SubnetAtomicBox<String?>("192.168.43.65")
        let kv = InMemoryKeyValueStore()
        let wifiStore = CarPlayLastReportedWiFiStore(store: kv)
        wifiStore.remember(ssid: "Home-5G")
        let wifi = try IAP2WiFiParameters(ssid: "Car-AP", password: "carpassword", channel: 36)
        let timings = IAP2SameDeviceActivator.Timings.forSameDevice(
            autoReassociate: true, joinsWiFiFirst: false, receiverIsOnCurrentWiFi: true)

        let activator = IAP2SameDeviceActivator(
            transport: transport,
            signer: signer,
            localAddress: "127.0.0.1",
            wifi: wifi,
            clock: clock,
            timings: timings,
            currentWiFiAddress: { wifiIP.get() },
            lastReportedWiFi: wifiStore,
            notes: notes)
        let beforeStart = clock.scheduledCount
        let handle = try await activator.activateIAP2(
            request: SameDeviceActivationRequest(
                deviceName: "CastLink", deviceID: "AA:BB:CC:DD:EE:FF", controlPort: 7000,
                prefer: .hd1080p30))
        let synArmed = await clock.newTimer(since: beforeStart, lasting: .milliseconds(100))
        XCTAssertTrue(synArmed)
        let beforeSyn = clock.scheduledCount
        clock.advance(by: .milliseconds(100))
        let requested = await waitUntil {
            notes.snapshot().contains { $0.topic == "carplay.iap2.session_requested" }
        }
        XCTAssertTrue(requested)
        let watchArmed = await clock.newTimer(since: beforeSyn, lasting: .milliseconds(100))
        XCTAssertTrue(watchArmed)

        // 2.5 s 踢断 → 400 ms 掉空发 rejoin。
        let beforePre = clock.scheduledCount
        for idx in 0..<25 {
            if idx < 24 {
                let stepped = await clock.advance(
                    by: .milliseconds(100), thenAwaitTimer: .milliseconds(100))
                XCTAssertTrue(stepped)
            } else {
                clock.advance(by: .milliseconds(100))
            }
        }
        let preArmed = await clock.newTimer(since: beforePre, lasting: .milliseconds(200))
        XCTAssertTrue(preArmed)
        let beforeDisassoc = clock.scheduledCount
        clock.advance(by: .milliseconds(200))
        let sawDisassoc = await waitUntil {
            notes.snapshot().contains {
                $0.topic == "carplay.iap2.reassociate" && $0["step"] == "disassociate"
            }
        }
        XCTAssertTrue(sawDisassoc)
        let firstPoll = await clock.newTimer(since: beforeDisassoc, lasting: .milliseconds(100))
        XCTAssertTrue(firstPoll)
        for _ in 0..<3 {
            let stepped = await clock.advance(
                by: .milliseconds(100), thenAwaitTimer: .milliseconds(100))
            XCTAssertTrue(stepped)
        }
        let beforeRejoin = clock.scheduledCount
        wifiIP.set(nil)
        clock.advance(by: .milliseconds(100))
        let sawRejoin = await waitUntil {
            notes.snapshot().contains {
                $0.topic == "carplay.iap2.reassociate" && $0["step"] == "rejoin"
            }
        }
        XCTAssertTrue(sawRejoin)
        let rejoinTimerArmed = await clock.newTimer(since: beforeRejoin, lasting: .seconds(55))
        XCTAssertTrue(rejoinTimerArmed)
        let afterRejoinPoll = await clock.newTimer(since: beforeRejoin, lasting: .milliseconds(100))
        XCTAssertTrue(afterRejoinPoll)

        // 推进 10 s（跨过 3 / 6 / 9 s）：en0 == nil 期间不得发出任何 retry=1/2/3 空发。
        for _ in 0..<100 {
            let stepped = await clock.advance(
                by: .milliseconds(100), thenAwaitTimer: .milliseconds(100))
            XCTAssertTrue(stepped)
        }
        let emptyRetries = notes.snapshot().filter {
            $0.topic == "carplay.iap2.msg" && $0["retry"] != nil
        }
        XCTAssertEqual(emptyRetries.count, 0, "en0 == nil 期间应跳过 3/6/9 s 空发 0x4301")

        // 第 10.1 s Wi‑Fi 恢复：watchAfterRejoin 当场补发 reassoc=returned。
        wifiIP.set("192.168.43.65")
        clock.advance(by: .milliseconds(100))
        let sawReturned = await waitUntil {
            notes.snapshot().contains {
                $0.topic == "carplay.iap2.msg" && $0["reassoc"] == "returned"
            }
        }
        XCTAssertTrue(sawReturned, "Wi‑Fi 回来后应立即补发 reassoc=returned")
        await handle.deactivate()
    }

    private func waitUntil(
        timeout: TimeInterval = 5, _ condition: @escaping @Sendable () async -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return await condition()
    }
}

private final class SubnetAtomicBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func get() -> T { lock.withLock { value } }
    func set(_ next: T) { lock.withLock { value = next } }
}

private struct SubnetGuardIdentityStore: CarPlayIdentityStore {
    let status: CarPlayIdentityStatus = .imported(Date(timeIntervalSince1970: 1_700_000_000))
    let mountConfig = CarPlayIdentityMountConfig()
}

private struct SubnetGuardAuthSigner: CarPlayAuthSigner {
    func certificateChain() throws -> Data { Data([0xDE, 0xAD, 0xBE, 0xEF]) }
    func sign(challenge: Data) throws -> Data { Data([0x53, 0x49, 0x47]) + challenge }
}

private struct SubnetGuardLocalAddresses: LocalAddressProvider {
    let address: String
    func currentAddresses() -> [LocalAddress] {
        [LocalAddress(interfaceName: "en0", address: address, prefixLength: 24)]
    }
}

private final class SubnetGuardNotes: DiagnosticNotes, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [DiagnosticNote] = []
    func record(_ note: DiagnosticNote) { lock.withLock { items.append(note) } }
    func snapshot() -> [DiagnosticNote] { lock.withLock { items } }
}

private actor SubnetGuardCountingTransport: IAP2ByteTransport {
    private(set) var startCount = 0
    private var continuation: AsyncStream<Data>.Continuation?

    func start(identifier: String, transportType: UInt8) async throws -> AsyncStream<Data> {
        startCount += 1
        let (stream, cont) = AsyncStream<Data>.makeStream()
        continuation = cont
        return stream
    }

    func send(_ data: Data) async throws {}

    func stop() async {
        continuation?.finish()
        continuation = nil
    }
}

private actor SubnetGuardIAP2Host: IAP2ByteTransport {
    private var decoder = IAP2LinkDecoder()
    private var continuation: AsyncStream<Data>.Continuation?
    private var hostSeq: UInt8 = 1
    private(set) var startSessionCount = 0

    func start(identifier: String, transportType: UInt8) async throws -> AsyncStream<Data> {
        decoder = IAP2LinkDecoder()
        hostSeq = 1
        let (stream, cont) = AsyncStream<Data>.makeStream()
        continuation = cont
        return stream
    }

    func send(_ data: Data) async throws {
        for event in try decoder.append(data) {
            switch event {
            case .presence:
                continuation?.yield(IAP2LinkPacket.presence)
            case .packet(let packet):
                if (packet.control & IAP2LinkPacket.Control.syn) != 0 {
                    let syn = try IAP2LinkPacket(
                        control: IAP2LinkPacket.Control.syn, sequence: nextSeq(),
                        acknowledgement: packet.sequence, session: 0,
                        payload: IAP2AccessoryMessages.initialSYNPayload
                    ).encoded()
                    continuation?.yield(syn)
                    try sendHostMessage(IAP2ControlMessage(id: IAP2AccessoryMessages.requestCertificate))
                } else if !packet.payload.isEmpty {
                    let msg = try IAP2ControlMessage.decode(packet.payload)
                    switch msg.id {
                    case IAP2AccessoryMessages.certificateResponse:
                        try sendHostMessage(
                            IAP2ControlMessage(
                                id: IAP2AccessoryMessages.requestChallenge,
                                parameters: [IAP2ControlParam(id: 0, value: Data([9, 8, 7, 6]))]))
                    case IAP2AccessoryMessages.challengeResponse:
                        try sendHostMessage(
                            IAP2ControlMessage(id: IAP2AccessoryMessages.authenticationSucceeded))
                        try sendHostMessage(
                            IAP2ControlMessage(id: IAP2AccessoryMessages.startIdentification))
                    case IAP2AccessoryMessages.identificationInformation:
                        try sendHostMessage(
                            IAP2ControlMessage(id: IAP2AccessoryMessages.identificationAccepted))
                        let stateParam = try IAP2ControlParam(id: 0, value: Data([1])).encoded()
                        try sendHostMessage(
                            IAP2ControlMessage(
                                id: IAP2AccessoryMessages.carPlayAvailable,
                                parameters: [
                                    IAP2ControlParam(id: 0, value: stateParam),
                                    IAP2ControlParam(id: 1, value: stateParam),
                                ]))
                    case IAP2AccessoryMessages.startCarPlaySession:
                        startSessionCount += 1
                    default:
                        break
                    }
                }
            }
        }
    }

    func stop() async {
        continuation?.finish()
        continuation = nil
    }

    private func nextSeq() -> UInt8 {
        defer { hostSeq &+= 1 }
        return hostSeq
    }

    private func sendHostMessage(_ message: IAP2ControlMessage) throws {
        let frame = try IAP2LinkPacket(
            control: IAP2LinkPacket.Control.ack, sequence: nextSeq(),
            acknowledgement: 0x10, session: 1, payload: try message.encoded()
        ).encoded()
        continuation?.yield(frame)
    }
}
