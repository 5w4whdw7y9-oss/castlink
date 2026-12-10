import BinaryPlist
import CarPlayCrypto
import CarPlayLoopback
import CarPlayReceiverControl
import CarPlaySameDevice
import CastLinkCore
import CastLinkPorts
import Foundation
import RTSPMessage
import XCTest

@testable import Simulation

/// Bonjour 广播注册取消/超时不卡启动与五处 `deviceID` 逐字一致性回归用例。
final class BonjourAdvertiseAndDeviceIDTests: XCTestCase {
    private let hd720p30 = NegotiatedFormat(
        width: 1280, height: 720, fps: 30, videoCodec: .h264, hasAudio: true)

    // MARK: - 1. 广播卡死超时：自动取消注册、记 protocol.timed_out、继续起 iAP2 不挡启动

    func testHangingAdvertiseTimesOutWithoutBlockingStartupAndCancelsRegistration() async throws {
        let clock = VirtualClock()
        let fabric = InMemoryFabric()
        let advertiser = HangingAdvertiser()
        let activator = StubActivator()
        let notes = NoteCapture()
        let env = RuntimeEnv(
            clock: clock, random: DeterministicRandom(), fabric: fabric,
            serviceAdvertiser: advertiser, notes: notes)

        let config = CarPlaySameDeviceConfig(
            controlEndpoint: TransportEndpoint("cp-timeout:7000"),
            mediaEndpoint: TransportEndpoint("cp-timeout:7100"),
            eventEndpoint: TransportEndpoint("cp-timeout:7200"),
            audioEndpoint: TransportEndpoint("cp-timeout:7300"),
            advertiseTimeout: .seconds(3))
        let source = CarPlaySameDeviceSource(
            identityStore: ImportedIdentity(),
            activator: activator,
            config: config)

        let prefer = hd720p30
        let startTask = Task {
            try await source.start(prefer: prefer, env: env)
        }

        // 等广播已进入挂起、且超时定时器已挂上虚拟时钟。
        let entered = await waitUntil { advertiser.enteredCount() == 1 && clock.pendingCount >= 1 }
        XCTAssertTrue(entered, "应进入 advertise 并挂上广播超时定时器")
        let activeBefore = await activator.activateCount()
        XCTAssertEqual(activeBefore, 0, "广播尚未超时前不应提前进入 iAP2 激活")

        // 拨钟 3 秒触发广播注册超时。
        clock.advance(by: .seconds(3))
        _ = try await startTask.value

        XCTAssertEqual(advertiser.cancelledCount(), 1, "广播超时时必须取消挂起的注册调用以释放底层资源")
        let activated = await activator.activateCount()
        XCTAssertEqual(activated, 1, "广播超时不得阻断后续 iAP2 启动")
        let recordedTimeout = notes.snapshot().contains { note in
            guard note.topic == "carplay.same_device.advertise_failed" else { return false }
            return note.fields.contains(where: { $0.name == "code" && $0.value == "protocol.timed_out" })
        }
        XCTAssertTrue(recordedTimeout, "应记 carplay.same_device.advertise_failed code=protocol.timed_out")
        XCTAssertEqual(clock.pendingCount, 0, "超时完成后不应残留定时器")

        await source.stop()
    }

    // MARK: - 2. 广播卡死期间上层取消 start：立刻退出、取消广播、释放全部监听口且不触发 iAP2

    func testCancellingStartDuringHangingAdvertiseCleansUpListenersAndExitsPromptly() async throws {
        let clock = VirtualClock()
        let fabric = InMemoryFabric()
        let advertiser = HangingAdvertiser()
        let activator = StubActivator()
        let env = RuntimeEnv(
            clock: clock, random: DeterministicRandom(), fabric: fabric,
            serviceAdvertiser: advertiser)

        let controlEP = TransportEndpoint("cp-cancel:7000")
        let config = CarPlaySameDeviceConfig(
            controlEndpoint: controlEP,
            mediaEndpoint: TransportEndpoint("cp-cancel:7100"),
            eventEndpoint: TransportEndpoint("cp-cancel:7200"),
            audioEndpoint: TransportEndpoint("cp-cancel:7300"),
            advertiseTimeout: .seconds(30))
        let source = CarPlaySameDeviceSource(
            identityStore: ImportedIdentity(),
            activator: activator,
            config: config)

        let prefer = hd720p30
        let startTask = Task {
            try await source.start(prefer: prefer, env: env)
        }

        let entered = await waitUntil { advertiser.enteredCount() == 1 && clock.pendingCount >= 1 }
        XCTAssertTrue(entered)

        // 不拨钟，直接取消 startTask：必须立即返回 CancellationError 并释放全部监听口。
        startTask.cancel()
        do {
            _ = try await startTask.value
            XCTFail("取消挂起中的 start() 不应成功返回")
        } catch is CancellationError {
            // 期望结果
        }

        XCTAssertEqual(advertiser.cancelledCount(), 1, "取消 start() 必须向下传递取消到 advertise()")
        let activated = await activator.activateCount()
        XCTAssertEqual(activated, 0, "已取消的启动不得继续触发 iAP2")
        XCTAssertEqual(clock.pendingCount, 0, "取消后不应残留超时定时器")

        // 四个监听口已释放，可立刻重新监听同一端口。
        let probeListener = try fabric.listen(on: controlEP)
        await probeListener.close()
    }

    // MARK: - 3. 五处 deviceID 逐字一致性回归（CoreAccessories / 0x1D01 / 0x4301 / Bonjour TXT / GET /info）

    func testDeviceIDIsIdenticalAcrossAllFiveCarPlaySurfaces() async throws {
        let clock = VirtualClock()
        let fabric = InMemoryFabric()
        let advertiser = CapturingAdvertiser()
        let transport = InspectableIAP2Transport()
        let signer = DummySigner()

        // 通过真实 CarPlayPairingIdentityStore 生成并持久化一份随机本地管理单播 MAC。
        let storage = MemoryPairingStorage()
        let pairing = CarPlayPairingIdentityStore(storage: storage)
        let controlEP = TransportEndpoint("cp-devid:7000")
        let baseConfig = pairing.configuration(
            from: CarPlaySameDeviceConfig(
                deviceName: "CastLink-DevID",
                controlEndpoint: controlEP,
                mediaEndpoint: TransportEndpoint("cp-devid:7100"),
                eventEndpoint: TransportEndpoint("cp-devid:7200"),
                audioEndpoint: TransportEndpoint("cp-devid:7300")))
        let expectedDeviceID = baseConfig.deviceID
        let expectedMACBytes = expectedDeviceID.split(separator: ":").compactMap { UInt8($0, radix: 16) }
        XCTAssertEqual(expectedMACBytes.count, 6)
        XCTAssertEqual(expectedDeviceID, expectedDeviceID.uppercased(), "deviceID 应为大写冒号分隔 MAC")

        let source = CarPlaySameDeviceSource.liveIAP2(
            identityStore: ImportedIdentity(),
            transport: transport,
            signer: signer,
            localAddress: "192.168.1.50",
            wifi: try IAP2WiFiParameters(ssid: "CarWiFi", password: "password123", channel: 36),
            clock: clock,
            config: baseConfig)
        let env = RuntimeEnv(
            clock: clock, random: DeterministicRandom(), fabric: fabric,
            serviceAdvertiser: advertiser)
        _ = try await source.start(prefer: hd720p30, env: env)

        // 处 1：Bonjour _airplay._tcp TXT 的 deviceid（以及其余 7 键齐备）。
        let rawAd = await advertiser.lastAdvertisement()
        let ad = try XCTUnwrap(rawAd)
        XCTAssertEqual(ad.type, ServiceType("_airplay._tcp"))
        XCTAssertEqual(ad.port, 7000)
        XCTAssertEqual(ad.txt["deviceid"], expectedDeviceID, "Bonjour TXT deviceid 必须逐字一致")
        XCTAssertEqual(ad.txt["pi"], baseConfig.pairingID)
        XCTAssertEqual(ad.txt["pk"]?.count, 64)
        XCTAssertEqual(ad.txt["flags"], "0x4")
        XCTAssertEqual(ad.txt["srcvers"], "509.11")
        XCTAssertEqual(ad.txt["protovers"], "1.1")
        XCTAssertNotNil(ad.txt["features"])
        XCTAssertNotNil(ad.txt["model"])

        // 处 2：CoreAccessories transport.start(identifier:) 传入的标识符。
        let startedID = await transport.startedIdentifier()
        XCTAssertEqual(startedID, expectedDeviceID, "CoreAccessories 连接 identifier 必须逐字一致")

        // 驱动 iAP2 握手收集 0x1D01 与 0x4301 报文。
        clock.advance(by: .milliseconds(100))
        let sawSYN = await waitUntil { await transport.outboundMessages().contains(where: { $0.isSYN }) }
        XCTAssertTrue(sawSYN)

        // 手机回 SYN-ACK → 0xAA05 → 0x1D00 → 收集 0x1D01 → 0x1D02 → 0x4300 → 收集 0x4301。
        let synAck = try IAP2LinkPacket(
            control: IAP2LinkPacket.Control.syn | IAP2LinkPacket.Control.ack,
            sequence: 1, acknowledgement: 0x10, session: 0,
            payload: IAP2AccessoryMessages.initialSYNPayload
        ).encoded()
        await transport.deliverFromHost(synAck)

        func sendHostControl(_ msg: IAP2ControlMessage, seq: UInt8) async throws {
            let pkt = try IAP2LinkPacket(
                control: IAP2LinkPacket.Control.ack, sequence: seq, acknowledgement: 0x10, session: 1,
                payload: try msg.encoded()
            ).encoded()
            await transport.deliverFromHost(pkt)
        }

        try await sendHostControl(
            IAP2ControlMessage(id: IAP2AccessoryMessages.authenticationSucceeded), seq: 2)
        try await sendHostControl(IAP2ControlMessage(id: IAP2AccessoryMessages.startIdentification), seq: 3)

        let gotID = await waitUntil {
            await transport.controlMessage(id: IAP2AccessoryMessages.identificationInformation) != nil
        }
        XCTAssertTrue(gotID, "应发出 0x1D01 识别报文")

        // 处 3：0x1D01 group 17 param 3（蓝牙 6 字节裸 MAC）。
        let rawIDMsg = await transport.controlMessage(id: IAP2AccessoryMessages.identificationInformation)
        let idMsg = try XCTUnwrap(rawIDMsg)
        let btGroup = try XCTUnwrap(idMsg.parameters.first(where: { $0.id == 17 }))
        let btChildren = try IAP2ControlParam.decodeAll(btGroup.value)
        let btMac = try XCTUnwrap(btChildren.first(where: { $0.id == 3 })?.value)
        XCTAssertEqual(btMac, Data(expectedMACBytes), "0x1D01 蓝牙 MAC 必须与 deviceID 逐字节一致")

        try await sendHostControl(
            IAP2ControlMessage(id: IAP2AccessoryMessages.identificationAccepted), seq: 4)
        let availGroup = IAP2ControlParam(
            id: 0, value: try IAP2ControlParam(id: 0, value: Data([1])).encoded())
        try await sendHostControl(
            IAP2ControlMessage(id: IAP2AccessoryMessages.carPlayAvailable, parameters: [availGroup]), seq: 5)

        let gotStart = await waitUntil {
            await transport.controlMessage(id: IAP2AccessoryMessages.startCarPlaySession) != nil
        }
        XCTAssertTrue(gotStart, "应发出 0x4301 会话启动报文")

        // 处 4：0x4301 param 3（C 字符串 deviceID）。
        let rawStartMsg = await transport.controlMessage(id: IAP2AccessoryMessages.startCarPlaySession)
        let startMsg = try XCTUnwrap(rawStartMsg)
        let startDevRaw = try XCTUnwrap(startMsg.parameters.first(where: { $0.id == 3 })?.value)
        XCTAssertEqual(
            startDevRaw, Data(expectedDeviceID.utf8) + Data([0]),
            "0x4301 第 3 项 deviceID 必须逐字一致")

        // 处 5：RTSP GET /info 里的 deviceID 与 bluetoothIDs。
        let control = try await fabric.connect(to: controlEP, from: "192.168.1.50")
        let inbox = CarPlayTestStreamInbox(control.incoming)
        defer { inbox.cancel() }
        let infoReq = RTSPMessage.encode(
            RTSPMessage.Request(method: "GET", uri: "/info", headers: RTSPHeaders([("CSeq", "1")])))
        try await control.send(infoReq)
        var acc = Data()
        var infoResp: RTSPMessage.Response?
        for _ in 0..<8 {
            acc.append(try await inbox.next(description: "GET /info 应答"))
            if let (resp, _) = try RTSPMessage.parseResponse(acc) {
                infoResp = resp
                break
            }
        }
        let resp = try XCTUnwrap(infoResp)
        XCTAssertEqual(resp.statusCode, 200)
        guard case .dict(let infoDict) = try BinaryPlist.parse(resp.body) else {
            return XCTFail("GET /info 应返回字典")
        }
        XCTAssertEqual(infoDict["deviceID"], .string(expectedDeviceID), "GET /info deviceID 必须逐字一致")
        XCTAssertEqual(
            infoDict["bluetoothIDs"], .array([.string(expectedDeviceID)]),
            "GET /info bluetoothIDs 必须逐字一致")

        await control.close()
        await source.stop()
    }

    private func waitUntil(
        attempts: Int = 400, condition: @Sendable () async -> Bool
    ) async -> Bool {
        for _ in 0..<attempts {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        return false
    }
}

// MARK: - 专用测试桩

private struct ImportedIdentity: CarPlayIdentityStore {
    let status: CarPlayIdentityStatus = .imported(Date(timeIntervalSince1970: 1_700_000_000))
    let mountConfig = CarPlayIdentityMountConfig()
}

private final class HangingAdvertiser: ServiceAdvertiser, @unchecked Sendable {
    private let lock = NSLock()
    private var entered = 0
    private var cancelled = 0

    func enteredCount() -> Int { lock.withLock { entered } }
    func cancelledCount() -> Int { lock.withLock { cancelled } }

    func advertise(_ service: ServiceAdvertisement) async throws -> any ServiceRegistration {
        lock.withLock { entered += 1 }
        return try await withTaskCancellationHandler {
            try await Task.sleep(nanoseconds: 60_000_000_000)
            return NoopRegistration()
        } onCancel: {
            self.lock.withLock { self.cancelled += 1 }
        }
    }
}

private final class CapturingAdvertiser: ServiceAdvertiser, Sendable {
    private actor Box {
        var last: ServiceAdvertisement?
        func set(_ ad: ServiceAdvertisement) { last = ad }
    }
    private let box = Box()

    func lastAdvertisement() async -> ServiceAdvertisement? { await box.last }

    func advertise(_ service: ServiceAdvertisement) async throws -> any ServiceRegistration {
        await box.set(service)
        return NoopRegistration()
    }
}

private struct NoopRegistration: ServiceRegistration {
    func update(txt: [String: String]) async throws {}
    func cancel() async {}
}

private actor StubActivator: SameDeviceActivator {
    private var count = 0
    func activateCount() -> Int { count }

    func activate(request: SameDeviceActivationRequest) async throws -> any SameDeviceActivationHandle {
        count += 1
        let (stream, cont) = AsyncStream<SameDeviceActivatorEvent>.makeStream()
        return Handle(events: stream, continuation: cont)
    }

    private final class Handle: SameDeviceActivationHandle, Sendable {
        let events: AsyncStream<SameDeviceActivatorEvent>
        private let continuation: AsyncStream<SameDeviceActivatorEvent>.Continuation
        init(
            events: AsyncStream<SameDeviceActivatorEvent>,
            continuation: AsyncStream<SameDeviceActivatorEvent>.Continuation
        ) {
            self.events = events
            self.continuation = continuation
        }
        func deactivate() async { continuation.finish() }
    }
}

private final class NoteCapture: DiagnosticNotes, @unchecked Sendable {
    private let lock = NSLock()
    private var list: [DiagnosticNote] = []
    func record(_ note: DiagnosticNote) { lock.withLock { list.append(note) } }
    func snapshot() -> [DiagnosticNote] { lock.withLock { list } }
}

private final class MemoryPairingStorage: CarPlayPairingIdentityStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var saved: Data?
    func read() throws -> Data? { lock.withLock { saved } }
    func write(_ record: Data) throws { lock.withLock { saved = record } }
}

private struct DummySigner: CarPlayAuthSigner {
    func certificateChain() throws -> Data { Data([0x30, 0x00]) }
    func sign(challenge: Data) throws -> Data { Data(repeating: 0xAB, count: 64) }
}

private actor InspectableIAP2Transport: IAP2ByteTransport {
    struct OutboundSummary: Sendable { let isSYN: Bool }

    private var identifier: String?
    private var continuation: AsyncStream<Data>.Continuation?
    private var decoder = IAP2LinkDecoder()
    private var summaries: [OutboundSummary] = []
    private var controlMessages: [IAP2ControlMessage] = []

    func start(identifier: String, transportType: UInt8) async throws -> AsyncStream<Data> {
        self.identifier = identifier
        let (stream, cont) = AsyncStream<Data>.makeStream()
        self.continuation = cont
        return stream
    }

    func send(_ data: Data) async throws {
        if let events = try? decoder.append(data) {
            for event in events {
                if case .packet(let pkt) = event {
                    let isSYN = (pkt.control & IAP2LinkPacket.Control.syn) != 0
                    summaries.append(OutboundSummary(isSYN: isSYN))
                    if !pkt.payload.isEmpty, let msg = try? IAP2ControlMessage.decode(pkt.payload) {
                        controlMessages.append(msg)
                    }
                }
            }
        }
    }

    func stop() async {
        continuation?.finish()
        continuation = nil
    }

    func deliverFromHost(_ data: Data) { continuation?.yield(data) }
    func startedIdentifier() -> String? { identifier }
    func outboundMessages() -> [OutboundSummary] { summaries }
    func controlMessage(id: UInt16) -> IAP2ControlMessage? { controlMessages.first { $0.id == id } }
}
