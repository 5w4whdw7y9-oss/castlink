import BinaryPlist
import CarPlayCrypto
import CarPlayLoopback
import CarPlayPairing
import CarPlayReceiverControl
import CarPlaySameDevice
import CarPlayScreenStream
import CastLinkCore
import CastLinkPorts
import Foundation
import PosixNetworking
import RTSPMessage
import Simulation
import SystemRuntime
import TLV8
import XCTest

/// 在**真实 POSIX TCP + UDP 回环套接字**上，
/// 用照参考实现（CarWithin）**能收下的写法**构造的假手机走通从 iAP2 到首帧画面、
/// UDP 音频/对时、事件通道双向命令与重启直连 `/pair-verify` 的完整链路。
///
/// 边界与证明范围：
/// - 本文件**独立手写**的部分：RTSP/HTTP 请求头与起始行（`RTSP/1.0` 与 `HTTP/1.1`）、`/auth-setup`
/// 请求体与 MFiSAP v1 AES-128-CTR 解密验签、SETUP 两段与高位置 1 的 64 位流号、RECORD/command/feedback/TEARDOWN、
/// H.264 `avcC` / H.265 `hvcC` 128 字节记录与加密帧、UDP `210` 对时与加密 BE L16 RTP 音频包。
/// - 本文件**复用我方控制器代码**的部分：`/pair-setup`（`CarPlaySetupController`）与 `/pair-verify`
/// （`CarPlayVerifyController`）。这两段只证明「经真实内核 TCP 套接字 + HAP 分帧可端到端走通」，
/// **不独立证明配对/验证字节与真手机一致**（字节级对照见 `Tools/reference-vectors/` 及对应参考向量用例）。
/// - 未覆盖的真实手机差异：① 这里只覆盖配件侧可接受的请求写法与真机诊断记录/公开日志观测到的请求次序，
/// 并不逐字节还原真机控制面原文；② 真机 Phase 1 SETUP 各扩展键的具体值类型按合理 plist 类型填充；
/// ③ 请求按一问一答顺序发送，不覆盖真机可能的管线粘包。
final class RealSocketReferencePhoneTests: XCTestCase {
    // 合法 H.264 1920×1080 High Profile 参数集（与 .hd1080p30 一致，保证诊断里 parameterSets 正常解析出 size/asked）。
    private let spsH264 = SyntheticH264.sps(displayWidth: 1920, displayHeight: 1080, profile: .high)
    private let ppsH264 = SyntheticH264.pps
    // 合法 H.265 1920×1080 Main10 参数集（同 HEVCSPSTests / PictureStreamTallyTests）。
    private let vpsH265 = hexBytes("40010c01ffff022000000300900000030000030078928090")
    private let spsH265 = hexBytes(
        "420101022000000300900000030000030078a003c08010e4d964a924caf0168080000003008000000f04")
    private let ppsH265 = hexBytes("4401c172b46240")
    private let startCode = Data([0x00, 0x00, 0x00, 0x01])

    // MARK: - 1. 首次配对全链：iAP2 → 真实 TCP 控制/事件/视频 + 真实 UDP 对时/音频 + 双向输入 + feedback/TEARDOWN

    func testFirstConnectionFullReferenceSequenceOverRealPosixSockets() async throws {
        let fabric = PosixTransportFabric(connectTimeoutMillis: 3000, sendTimeoutMillis: 3000)
        let datagrams = PosixDatagramFabric()
        let clock = SystemClock()
        let random = SystemRandom()
        let directory = InMemoryServiceDirectory()
        let notes = RealSocketNotes()
        let storage = MemoryPairingStorage()

        let store = CarPlayPairingIdentityStore(storage: storage, notes: notes)
        XCTAssertEqual(store.origin, .created)

        let ports = try await reserveFreePorts(count: 4, using: fabric)
        let baseConfig = CarPlaySameDeviceConfig(
            deviceName: "CastLink-RefPhone",
            controlEndpoint: TransportEndpoint("127.0.0.1:\(ports[0])"),
            mediaEndpoint: TransportEndpoint("127.0.0.1:\(ports[1])"),
            eventEndpoint: TransportEndpoint("127.0.0.1:\(ports[2])"),
            audioEndpoint: TransportEndpoint("127.0.0.1:\(ports[3])"),
            setupPIN: "3939")
        let config = store.configuration(from: baseConfig)

        let iap2Host = RealSocketIAP2Host()
        let signer = DeterministicAuthSigner()
        let authSetup = CarPlayAuthSetupResponder(signer: signer)
        let wifi = try IAP2WiFiParameters(ssid: "CarWiFi-5G", password: "testpassword123", channel: 36)
        let addresses = StaticLocalAddresses([
            LocalAddress(interfaceName: "en0", address: "192.168.10.2", prefixLength: 24)
        ])
        let thisPhone = PeerAdmissions.thisDevice(addresses)

        let source = CarPlaySameDeviceSource.liveIAP2(
            identityStore: ImportedIdentityStub(),
            transport: iap2Host,
            signer: signer,
            localAddress: "192.168.10.2",
            wifi: wifi,
            clock: clock,
            timings: IAP2SameDeviceActivator.Timings(
                synDelay: .milliseconds(10),
                sessionStartTimeout: .seconds(10),
                controlConnectTimeout: .seconds(15),
                startSessionRetryDelays: [.seconds(2), .seconds(4)]),
            config: config,
            authSetup: authSetup.handler,
            onPairing: store.onPairing,
            peerAdmission: thisPhone,
            notes: notes)

        let env = RuntimeEnv(
            clock: clock, random: random, fabric: fabric,
            serviceBrowser: directory, serviceAdvertiser: directory,
            datagrams: datagrams, localAddresses: addresses, notes: notes)

        let frames = try await source.start(prefer: .hd1080p30, env: env)
        defer {
            Task { await source.stop() }
        }

        // 1. iAP2 全程跑到 0x4301（真实 SystemClock 触发 10ms SYN）。
        let gotStart = try await waitBounded(seconds: 3, "0x4301 发出") {
            await iap2Host.receivedStartSession() != nil
        }
        XCTAssertTrue(gotStart)
        let startMsgOpt = await iap2Host.receivedStartSession()
        let startMsg = try XCTUnwrap(startMsgOpt)
        let idMsgOpt = await iap2Host.receivedIdentification()
        let idMsg = try XCTUnwrap(idMsgOpt)

        // 核对跨通道 deviceID 一致性：0x1D01 蓝牙组、0x4301 参数 3、Bonjour TXT 均与 config.deviceID 同源。
        let airplayInstance = try await withBoundedTimeout(seconds: 2) { () -> ServiceInstance? in
            for try await event in directory.browse(ServiceType("_airplay._tcp")) {
                if case .appeared(let instance) = event { return instance }
            }
            return nil
        }
        let airplayTXT: [String: String] = try XCTUnwrap(airplayInstance?.txt)
        XCTAssertEqual(airplayTXT["deviceid"], config.deviceID)
        XCTAssertEqual(airplayTXT["pi"], config.pairingID)
        XCTAssertEqual(
            startMsg.parameters.first(where: { $0.id == 3 })?.value,
            Data((config.deviceID + "\0").utf8))
        let btMac = config.deviceID.split(separator: ":").compactMap { UInt8($0, radix: 16) }
        XCTAssertEqual(btMac.count, 6)
        XCTAssertTrue(
            idMsg.parameters.contains(where: { $0.id == 17 && $0.value.range(of: Data(btMac)) != nil }),
            "0x1D01 蓝牙参数组应包含同一 6 字节 MAC")

        // 2. 假手机经真实 TCP 连控制口：连入瞬间应立即停 0x4301 重发。
        let phone = try await ReferenceWirePhone.connect(
            to: TransportEndpoint("127.0.0.1:\(ports[0])"), fabric: fabric, proto: "RTSP/1.0")
        let retriesStopped = try await waitBounded(seconds: 2, "TCP 连入即停 0x4301 重发") {
            notes.snapshot().contains { $0.topic == "carplay.iap2.retries_stopped" }
        }
        XCTAssertTrue(retriesStopped)

        // 3. OPTIONS + GET /info（核对 deviceID / pi / displays / audioLatencies / hidLanguages）。
        let optResp = try await phone.exchange(method: "OPTIONS", uri: "*")
        XCTAssertEqual(optResp.statusCode, 200)
        XCTAssertNotNil(optResp.headers["Public"])

        let infoResp = try await phone.exchange(method: "GET", uri: "/info")
        XCTAssertEqual(infoResp.statusCode, 200)
        guard case .dict(let infoDict) = try BinaryPlist.parse(infoResp.body) else {
            return XCTFail("/info 应返回 binary plist 字典")
        }
        XCTAssertEqual(infoDict["deviceID"], .string(config.deviceID))
        XCTAssertNotNil(infoDict["displays"])
        XCTAssertNotNil(infoDict["audioLatencies"])
        XCTAssertNotNil(infoDict["hidDevices"])

        // 4. POST /auth-setup（MFiSAP v1：真实 X25519 + AES-128-CTR 解密验签）。
        try await phone.performAuthSetup(expectedCertificate: signer.certificateData) {
            challenge, signature in
            try signer.verify(challenge: challenge, signature: signature)
        }

        // 5. 完整 3 步 SRP-6a POST /pair-setup → 验证 CarPlayPairingIdentityStore 立即持久化。
        let controller = CarPlayCrypto.generateEd25519()
        let controllerID = Data("ref-iphone-01".utf8)
        let (accID, accLTPK) = try await phone.performPairSetup(
            pin: "3939", controllerID: controllerID,
            controllerLTSK: controller.privateKey, controllerLTPK: controller.publicKey)
        XCTAssertEqual(accID, config.accessoryID)
        XCTAssertEqual(accLTPK, store.identity.publicKey)
        XCTAssertEqual(store.identity.knownControllers[controllerID], controller.publicKey)

        // 6. POST /pair-verify → 切 HAP 加密通道并触发 call_started（接了 /auth-setup 时 45s 超时在画面连上后取消）。
        let secret = try await phone.performPairVerify(
            controllerID: controllerID, controllerLTSK: controller.privateKey, accessoryLTPK: accLTPK)
        let callStarted = try await waitBounded(seconds: 2, "pair-verify 后置 call_started") {
            notes.snapshot().contains { $0.topic == "carplay.same_device.call_started" }
        }
        XCTAssertTrue(callStarted)

        // 7. 加密 SETUP Phase 1（带真实 UDP timingPort）→ 连真实 TCP 事件通道 + 真实 UDP 210/211 对时。
        let phoneTimingSocket = try datagrams.bind(port: 0, options: DatagramOptions())
        defer { Task { await phoneTimingSocket.close() } }
        let phase1Dict = try await phone.setupPhase1(
            host: "127.0.0.1", phoneTimingPort: Int(phoneTimingSocket.localPort))
        guard case .integer(let eventPort)? = phase1Dict["eventPort"], eventPort > 0,
            case .integer(let receiverTimingPort)? = phase1Dict["timingPort"], receiverTimingPort > 0
        else {
            return XCTFail("SETUP Phase 1 应返回真实 eventPort 与 timingPort：\(phase1Dict)")
        }

        let eventClient = try await ReferenceEventClient.connect(
            host: "127.0.0.1", port: Int(eventPort), secret: secret, fabric: fabric)
        defer { Task { await eventClient.close() } }

        // 真实内核 UDP 对时：手机发 210 → 接收端回 211 并原样回显 8 字节发送时间戳。
        let stamp = Data([0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88])
        let timingReq210 = Data([0x80, 210, 0x00, 0x07]) + Data(count: 20) + stamp
        try await phoneTimingSocket.send(
            timingReq210, to: DatagramEndpoint(host: "127.0.0.1", port: UInt16(receiverTimingPort)))
        let gotTiming211 = try await receiveMatchingDatagram(
            from: phoneTimingSocket, timeoutSeconds: 2,
            where: { $0.data.count == 32 && $0.data[1] == 211 && Data($0.data[8..<16]) == stamp })
        XCTAssertNotNil(gotTiming211, "真实 UDP 对时口应回 32 字节 211 并回显时间戳")

        // 8. 加密 SETUP Phase 2：高位置 1 的 64 位 streamConnectionID（视频 110 + 媒体音频 100）。
        let videoConnID: UInt64 = 0x9A8B_7C6D_5E4F_3A21
        let audioConnID: UInt64 = 0xB1C2_D3E4_F506_1728
        let phase2 = try await phone.setupStreams(
            host: "127.0.0.1", videoConnID: videoConnID, audioConnID: audioConnID)
        XCTAssertEqual(phase2.videoDataPort, ports[1])
        XCTAssertGreaterThan(phase2.audioDataPort, 0)
        XCTAssertGreaterThan(phase2.audioControlPort, 0)
        XCTAssertEqual(phase2.echoedAudioConnID, audioConnID, "高位置 1 的 64 位流号必须无损回填")

        // 9. RECORD + 控制口 POST /command（requestUI）。
        let recordResp = try await phone.exchange(method: "RECORD", uri: "rtsp://127.0.0.1/1")
        XCTAssertEqual(recordResp.statusCode, 200)
        let cmdBody = try BinaryPlist.serialize(.dict(["type": .string("requestUI")]))
        let cmdResp = try await phone.exchange(
            method: "POST", uri: "/command", body: cmdBody, contentType: CarPlayReceiverControl.plistType)
        XCTAssertEqual(cmdResp.statusCode, 200)

        // 10. 真实 TCP 画面口推 H.264（avcC + 加密 IDR + Delta）+ 真实 UDP 声音口推加密 BE L16 PCM。
        let videoTransport = try await fabric.connect(
            to: TransportEndpoint("127.0.0.1:\(phase2.videoDataPort)"))
        defer { Task { await videoTransport.close() } }
        let videoKey = ReferenceWirePhone.streamKey(secret: secret, connectionID: videoConnID)
        let idr = startCode + Data([0x65, 0x88, 0x01, 0xAA])
        let delta = startCode + Data([0x41, 0x9A, 0x02, 0xBB])
        try await videoTransport.send(ReferenceWirePhone.avcConfigRecord(sps: spsH264, pps: ppsH264))
        try await videoTransport.send(
            try ReferenceWirePhone.sealedVideoRecord(idr, counter: 0, key: videoKey))
        try await videoTransport.send(
            try ReferenceWirePhone.sealedVideoRecord(delta, counter: 1, key: videoKey))

        let phoneAudioSocket = try datagrams.bind(port: 0, options: DatagramOptions())
        defer { Task { await phoneAudioSocket.close() } }
        let audioKey = ReferenceWirePhone.streamKey(secret: secret, connectionID: audioConnID)
        let bePCM = Data([0x12, 0x34, 0xFF, 0xFF, 0x80, 0x00, 0x7F, 0xFF])
        let expectedLEPCM = Data([0x34, 0x12, 0xFF, 0xFF, 0x00, 0x80, 0xFF, 0x7F])
        let rtpPacket = try ReferenceWirePhone.encryptedAudioRTP(
            bePCM, seq: 1, timestamp: 480, ssrc: 0x1122_3344, counter: 0, key: audioKey)
        try await phoneAudioSocket.send(
            rtpPacket, to: DatagramEndpoint(host: "127.0.0.1", port: UInt16(phase2.audioDataPort)))

        // 收集帧流：确认收到 2 帧画面（带着参数集的 IDR + Delta；参数集那条记录不单独成帧）与 1 个字节序
        // 反转后的 LE PCM 音频帧。
        let collected = try await collectFrames(
            from: frames, wantVideos: 2, wantAudios: 1, timeoutSeconds: 5)
        XCTAssertEqual(collected.videos.count, 2)
        XCTAssertEqual(collected.videos[0].codec, VideoCodec.h264)
        XCTAssertEqual(
            collected.videos[0].annexB, startCode + spsH264 + startCode + ppsH264 + idr,
            "关键帧前面带着开流时那份参数集")
        XCTAssertTrue(collected.videos[0].keyframe)
        XCTAssertFalse(collected.videos[1].keyframe)
        XCTAssertEqual(collected.audios.count, 1)
        XCTAssertEqual(collected.audios[0].payload, expectedLEPCM)
        let controlConnected = try await waitBounded(seconds: 2, "画面连上后取消 45s 超时并记 control_connected") {
            notes.snapshot().contains { $0.topic == "carplay.iap2.control_connected" }
        }
        XCTAssertTrue(controlConnected)
        let h264ParamNote = try XCTUnwrap(
            notes.snapshot().first {
                $0.topic == "carplay.receiver.video" && $0["event"] == "parameterSets"
            })
        XCTAssertNil(h264ParamNote["parse"])
        XCTAssertEqual(h264ParamNote["codec"], "h264")
        XCTAssertEqual(h264ParamNote["profile"], "100")
        XCTAssertEqual(h264ParamNote["size"], "1920x1080")
        XCTAssertEqual(h264ParamNote["asked"], "1920x1080")

        // 11. 双向输入经真实 TCP 事件通道送达假手机（含 Home 键中性释放 [0,0,0,0]）。
        await source.inject(.touch(TouchEvent(phase: .began, point: NormalizedPoint(x: 0.5, y: 0.25))))
        await source.inject(.touch(TouchEvent(phase: .ended, point: NormalizedPoint(x: 0.5, y: 0.25))))
        await source.inject(.key(KeyEvent(.home)))
        // 事件口一连上，接收端先发一条此刻的昼夜（开场；没人报过是白天），之后才是这 4 条。
        let receivedAll = try await eventClient.waitForCommands(count: 5, timeoutSeconds: 3)
        XCTAssertEqual(
            receivedAll.first,
            .dict(["type": .string("setNightMode"), "params": .dict(["nightMode": .bool(false)])]),
            "事件口的开场是一条昼夜")
        let receivedHID = Array(receivedAll.dropFirst())
        XCTAssertEqual(receivedHID.count, 4, "2 次触控 + Home 按下 + Home 中性释放")
        let reports = receivedHID.compactMap { dict -> Data? in
            guard case .dict(let root) = dict,
                case .string("hidSendReport")? = root["type"],
                case .data(let report)? = root["hidReport"]
            else { return nil }
            return report
        }
        XCTAssertEqual(reports.count, 4)
        XCTAssertEqual(reports.last, Data([0, 0, 0, 0]), "Home 键必须补发中性释放防止粘连")

        // 12. POST /feedback（有活音频流时应返回 binary plist 含 streams）。
        let fbResp = try await phone.exchange(
            method: "POST", uri: "/feedback",
            body: try BinaryPlist.serialize(.dict([:])),
            contentType: CarPlayReceiverControl.plistType)
        XCTAssertEqual(fbResp.statusCode, 200)
        guard case .dict(let fbDict) = try BinaryPlist.parse(fbResp.body),
            case .array(let fbStreams)? = fbDict["streams"]
        else {
            return XCTFail("存在活跃音频流时 /feedback 应返回 streams 列表")
        }
        XCTAssertEqual(fbStreams.count, 1)

        // 13. 分流 TEARDOWN（仅拆音频）→ 全拆 TEARDOWN → 干净收场。
        let tdAudio = try await phone.exchange(
            method: "TEARDOWN", uri: "rtsp://127.0.0.1/1",
            body: try BinaryPlist.serialize(
                .dict(["streams": .array([.dict(["type": .integer(100)])])])),
            contentType: CarPlayReceiverControl.plistType)
        XCTAssertEqual(tdAudio.statusCode, 200)

        let tdAll = try await phone.exchange(method: "TEARDOWN", uri: "rtsp://127.0.0.1/1")
        XCTAssertEqual(tdAll.statusCode, 200)

        await phone.close()
        await source.stop()
    }

    // MARK: - 2. 重启直连 /pair-verify + HTTP/1.1 + 验证后 /auth-setup + H.265 画面流

    func testReconnectSkipsPairSetupRunsAuthSetupAfterVerifyOverHTTP11AndStreamsHEVC() async throws {
        let fabric = PosixTransportFabric(connectTimeoutMillis: 3000, sendTimeoutMillis: 3000)
        let datagrams = PosixDatagramFabric()
        let clock = SystemClock()
        let random = SystemRandom()
        let storage = MemoryPairingStorage()

        // 预置已配对控制器身份（模拟重启加载已持久化档案）。
        let controller = CarPlayCrypto.generateEd25519()
        let controllerID = Data("ref-iphone-hevc".utf8)
        let seedStore = CarPlayPairingIdentityStore(storage: storage, notes: nil)
        seedStore.onPairing(controllerID, controller.publicKey)

        let notes = RealSocketNotes()
        let loadedStore = CarPlayPairingIdentityStore(storage: storage, notes: notes)
        XCTAssertEqual(loadedStore.origin, .loaded)

        let ports = try await reserveFreePorts(count: 4, using: fabric)
        let config = loadedStore.configuration(
            from: CarPlaySameDeviceConfig(
                deviceName: "CastLink-HEVC",
                controlEndpoint: TransportEndpoint("127.0.0.1:\(ports[0])"),
                mediaEndpoint: TransportEndpoint("127.0.0.1:\(ports[1])"),
                eventEndpoint: TransportEndpoint("127.0.0.1:\(ports[2])"),
                audioEndpoint: TransportEndpoint("127.0.0.1:\(ports[3])")))

        let signer = DeterministicAuthSigner()
        let source = CarPlaySameDeviceSource.liveIAP2(
            identityStore: ImportedIdentityStub(),
            transport: RealSocketIAP2Host(),
            signer: signer,
            localAddress: "192.168.10.2",
            clock: clock,
            timings: IAP2SameDeviceActivator.Timings(
                synDelay: .milliseconds(10),
                sessionStartTimeout: .seconds(10),
                controlConnectTimeout: .seconds(15),
                startSessionRetryDelays: [.seconds(2)]),
            config: config,
            authSetup: CarPlayAuthSetupResponder(signer: signer).handler,
            onPairing: loadedStore.onPairing,
            notes: notes)

        let env = RuntimeEnv(
            clock: clock, random: random, fabric: fabric,
            datagrams: datagrams, notes: notes)

        let frames = try await source.start(prefer: .hd1080p30, env: env)
        defer { Task { await source.stop() } }

        // 假手机改用 HTTP/1.1 起始行，跳过 /pair-setup，直走 /pair-verify，随后在加密通道里做 /auth-setup。
        let phone = try await ReferenceWirePhone.connect(
            to: TransportEndpoint("127.0.0.1:\(ports[0])"), fabric: fabric, proto: "HTTP/1.1")
        defer { Task { await phone.close() } }

        let secret = try await phone.performPairVerify(
            controllerID: controllerID, controllerLTSK: controller.privateKey,
            accessoryLTPK: loadedStore.identity.publicKey)

        // 加密通道内执行 POST /auth-setup（真实 iOS 顺序变体）。
        try await phone.performAuthSetup(expectedCertificate: signer.certificateData) {
            challenge, signature in
            try signer.verify(challenge: challenge, signature: signature)
        }

        _ = try await phone.setupPhase1(host: "127.0.0.1", phoneTimingPort: 0)
        let videoConnID: UInt64 = 42
        let setup2 = try await phone.setupStreams(
            host: "127.0.0.1", videoConnID: videoConnID, audioConnID: nil)
        let recResp = try await phone.exchange(method: "RECORD", uri: "rtsp://127.0.0.1/1")
        XCTAssertEqual(recResp.statusCode, 200)

        // 推合法 H.265 1920×1080 hvcC（VPS + SPS + PPS）+ 加密 IDR_W_RADL（NAL type 19）。
        let videoTransport = try await fabric.connect(
            to: TransportEndpoint("127.0.0.1:\(setup2.videoDataPort)"))
        defer { Task { await videoTransport.close() } }
        // NAL type = (0x26 >> 1) & 0x3F = 19 (IDR_W_RADL)
        let hevcIDR = startCode + Data([0x26, 0x01, 0xAF, 0x01])
        let videoKey = ReferenceWirePhone.streamKey(secret: secret, connectionID: videoConnID)
        try await videoTransport.send(
            ReferenceWirePhone.hvcConfigRecord(vps: vpsH265, sps: spsH265, pps: ppsH265))
        try await videoTransport.send(
            try ReferenceWirePhone.sealedVideoRecord(hevcIDR, counter: 0, key: videoKey))

        // 参数集那条记录不单独成帧：第一帧就是带着参数集的关键帧。
        let collected = try await collectFrames(
            from: frames, wantVideos: 1, wantAudios: 0, timeoutSeconds: 5)
        XCTAssertEqual(collected.videos.count, 1)
        XCTAssertEqual(collected.videos[0].codec, VideoCodec.h265)
        XCTAssertTrue(collected.videos[0].keyframe)

        let hevcParamNote = try XCTUnwrap(
            notes.snapshot().first {
                $0.topic == "carplay.receiver.video" && $0["event"] == "parameterSets"
            })
        XCTAssertNil(hevcParamNote["parse"])
        XCTAssertEqual(hevcParamNote["codec"], "h265")
        XCTAssertEqual(hevcParamNote["profile"], "2")
        XCTAssertEqual(hevcParamNote["level"], "120")
        XCTAssertEqual(hevcParamNote["tier"], "main")
        XCTAssertEqual(hevcParamNote["bitDepth"], "10")
        XCTAssertEqual(hevcParamNote["size"], "1920x1080")
        XCTAssertEqual(hevcParamNote["asked"], "1920x1080")

        await source.stop()
    }

    // MARK: - 3. 真实 POSIX 套接字上非本机准入在读首字节前直接拒收并记诊断

    func testForeignPeerIsRejectedBeforeHandshakeOverRealPosixSockets() async throws {
        let fabric = PosixTransportFabric(connectTimeoutMillis: 3000, sendTimeoutMillis: 3000)
        let clock = SystemClock()
        let notes = RealSocketNotes()
        let ports = try await reserveFreePorts(count: 4, using: fabric)
        let config = CarPlaySameDeviceConfig(
            controlEndpoint: TransportEndpoint("127.0.0.1:\(ports[0])"),
            mediaEndpoint: TransportEndpoint("127.0.0.1:\(ports[1])"),
            eventEndpoint: TransportEndpoint("127.0.0.1:\(ports[2])"),
            audioEndpoint: TransportEndpoint("127.0.0.1:\(ports[3])"))

        // 模拟拒绝连入来源（例如陌生局域网主机）。
        let source = CarPlaySameDeviceSource.liveIAP2(
            identityStore: ImportedIdentityStub(),
            transport: RealSocketIAP2Host(),
            signer: DeterministicAuthSigner(),
            localAddress: "192.168.10.2",
            clock: clock,
            config: config,
            peerAdmission: { _ in false },
            notes: notes)

        let env = RuntimeEnv(clock: clock, random: SystemRandom(), fabric: fabric, notes: notes)
        _ = try await source.start(prefer: .hd1080p30, env: env)
        defer { Task { await source.stop() } }

        let intruder = try await fabric.connect(to: TransportEndpoint("127.0.0.1:\(ports[0])"))
        defer { Task { await intruder.close() } }
        let incomingStream = intruder.incoming
        let firstChunk = try await withBoundedTimeout(seconds: 2) { () -> Data? in
            for await chunk in incomingStream { return chunk }
            return nil
        }
        XCTAssertNil(firstChunk, "被准入拒绝的连接应立即关闭且不返回任何字节")

        let rejectedLogged = try await waitBounded(seconds: 2, "记录 carplay.receiver.rejected") {
            notes.snapshot().contains {
                $0.topic == "carplay.receiver.rejected" && $0["port"] == "control"
                    && $0["from"] == "127.0.0.1"
            }
        }
        XCTAssertTrue(rejectedLogged)
        await source.stop()
    }

    // MARK: - 4. 真实 iPhone 日志次序：无 OPTIONS、验证后 /auth-setup、17 键 Phase 1、事件口、/info、RECORD、3 条 /command、流 110 SETUP、空正文 /feedback

    func testRealIPhoneLogOrderOverRealPosixSockets() async throws {
        let fabric = PosixTransportFabric(connectTimeoutMillis: 3000, sendTimeoutMillis: 3000)
        let datagrams = PosixDatagramFabric()
        let clock = SystemClock()
        let random = SystemRandom()
        let notes = RealSocketNotes()
        let storage = MemoryPairingStorage()
        let store = CarPlayPairingIdentityStore(storage: storage, notes: notes)

        let ports = try await reserveFreePorts(count: 4, using: fabric)
        let config = store.configuration(
            from: CarPlaySameDeviceConfig(
                deviceName: "CastLink-RealOrder",
                controlEndpoint: TransportEndpoint("127.0.0.1:\(ports[0])"),
                mediaEndpoint: TransportEndpoint("127.0.0.1:\(ports[1])"),
                eventEndpoint: TransportEndpoint("127.0.0.1:\(ports[2])"),
                audioEndpoint: TransportEndpoint("127.0.0.1:\(ports[3])"),
                setupPIN: "3939"))

        let signer = DeterministicAuthSigner()
        let source = CarPlaySameDeviceSource.liveIAP2(
            identityStore: ImportedIdentityStub(),
            transport: RealSocketIAP2Host(),
            signer: signer,
            localAddress: "192.168.10.2",
            clock: clock,
            timings: IAP2SameDeviceActivator.Timings(
                synDelay: .milliseconds(10),
                sessionStartTimeout: .seconds(10),
                controlConnectTimeout: .seconds(15),
                startSessionRetryDelays: [.seconds(2)]),
            config: config,
            authSetup: CarPlayAuthSetupResponder(signer: signer).handler,
            onPairing: store.onPairing,
            notes: notes)

        let env = RuntimeEnv(
            clock: clock, random: random, fabric: fabric, datagrams: datagrams, notes: notes)

        let frames = try await source.start(prefer: .hd1080p30, env: env)
        defer { Task { await source.stop() } }

        let phone = try await ReferenceWirePhone.connect(
            to: TransportEndpoint("127.0.0.1:\(ports[0])"), fabric: fabric, proto: "RTSP/1.0")
        defer { Task { await phone.close() } }

        // 1. 不发 OPTIONS、配对前不问 /info；直接 /pair-setup ×3 → /pair-verify ×2（36 字节 UUID 标识对齐真机长度）。
        let controller = CarPlayCrypto.generateEd25519()
        let controllerID = Data("12345678-1234-5678-9ABC-DEF012345678".utf8)
        XCTAssertEqual(controllerID.count, 36)
        let (accID, accLTPK) = try await phone.performPairSetup(
            pin: "3939", controllerID: controllerID,
            controllerLTSK: controller.privateKey, controllerLTPK: controller.publicKey)
        XCTAssertEqual(accID, config.accessoryID)
        XCTAssertEqual(accLTPK, store.identity.publicKey)

        let secret = try await phone.performPairVerify(
            controllerID: controllerID, controllerLTSK: controller.privateKey, accessoryLTPK: accLTPK)

        // 2. /auth-setup 在验证之后（加密通道内，33 字节请求体）。
        try await phone.performAuthSetup(expectedCertificate: signer.certificateData) {
            challenge, signature in
            try signer.verify(challenge: challenge, signature: signature)
        }

        // 3. 第一段 SETUP：带齐真机日志观测到的 17 个键与 14 项 features。
        let phoneTimingSocket = try datagrams.bind(port: 0, options: DatagramOptions())
        defer { Task { await phoneTimingSocket.close() } }
        let proposedFeatures: [BinaryPlist.Value] = [
            "uiContext", "viewAreas", "cornerMasks", "focusTransfer", "h.264Level5.1",
            "mainBuffered", "altScreen", "enhancedSiri", "hevc", "vehicleStateProtocol",
            "sessionManagement", "videoPlayback", "logTransfer", "iAPChannel",
        ].map(BinaryPlist.Value.string)
        let phase1Dict = try await phone.setupPhase1(
            host: "127.0.0.1",
            payload: [
                "deviceID": .string("AA:BB:CC:DD:EE:FF"),
                "diagnosticsAndUsage": .bool(false),
                "features": .array(proposedFeatures),
                "internalBuild": .bool(false),
                "keepAliveLowPower": .bool(true),
                "macAddress": .string("AA:BB:CC:DD:EE:FF"),
                "model": .string("iPhone17,2"),
                "name": .string("iPhone"),
                "osBuildVersion": .string("24A100"),
                "osName": .string("iPhone OS"),
                "osVersion": .string("27.2"),
                "sessionCorrelationUUID": .string("11111111-2222-3333-4444-555555555555"),
                "sessionUUID": .string("66666666-7777-8888-9999-AAAAAAAAAAAA"),
                "sourceVersion": .string("855.31.1"),
                "statsCollectionEnabled": .bool(false),
                "timingPort": .integer(Int64(phoneTimingSocket.localPort)),
                "updateSessionRequest": .dict([:]),
            ])
        guard case .integer(let eventPort)? = phase1Dict["eventPort"], eventPort > 0,
            case .integer(let receiverTimingPort)? = phase1Dict["timingPort"], receiverTimingPort > 0,
            case .array(let enabledFeatures)? = phase1Dict["enabledFeatures"]
        else {
            return XCTFail("Phase 1 SETUP 应返回 eventPort、timingPort 与 enabledFeatures：\(phase1Dict)")
        }
        XCTAssertTrue(enabledFeatures.contains(.string("viewAreas")))

        // 4. 手机连事件口，随后在加密通道内发 GET /info。
        let eventClient = try await ReferenceEventClient.connect(
            host: "127.0.0.1", port: Int(eventPort), secret: secret, fabric: fabric)
        defer { Task { await eventClient.close() } }
        let eventOpened = try await waitBounded(seconds: 2, "事件通道打开") {
            notes.snapshot().contains { $0.topic == "carplay.same_device.event_channel_opened" }
        }
        XCTAssertTrue(eventOpened)

        let infoResp = try await phone.exchange(method: "GET", uri: "/info")
        XCTAssertEqual(infoResp.statusCode, 200)
        guard case .dict(let infoDict) = try BinaryPlist.parse(infoResp.body) else {
            return XCTFail("/info 应返回 binary plist 字典")
        }
        XCTAssertEqual(infoDict["deviceID"], .string(config.deviceID))

        // 5. RECORD 在流 SETUP 之前，紧接着 3 条 POST /command（modesChanged / disableBluetooth / modesChanged）。
        let recordResp = try await phone.exchange(method: "RECORD", uri: "rtsp://127.0.0.1/1")
        XCTAssertEqual(recordResp.statusCode, 200)

        for cmdType in ["modesChanged", "disableBluetooth", "modesChanged"] {
            let cmdBody = try BinaryPlist.serialize(.dict(["type": .string(cmdType)]))
            let cmdResp = try await phone.exchange(
                method: "POST", uri: "/command", body: cmdBody,
                contentType: CarPlayReceiverControl.plistType)
            XCTAssertEqual(cmdResp.statusCode, 200, "POST /command (\(cmdType)) 应返回 200")
        }

        // 6. 流的 SETUP（仅要 110 画面流）→ 画面口连上推首帧 → 空正文 POST /feedback。
        let videoConnID: UInt64 = 0xA1B2_C3D4_E5F6_0718
        let phase2 = try await phone.setupStreams(
            host: "127.0.0.1", videoConnID: videoConnID, audioConnID: nil)
        XCTAssertEqual(phase2.videoDataPort, ports[1])

        let videoTransport = try await fabric.connect(
            to: TransportEndpoint("127.0.0.1:\(phase2.videoDataPort)"))
        defer { Task { await videoTransport.close() } }
        let videoKey = ReferenceWirePhone.streamKey(secret: secret, connectionID: videoConnID)
        let idr = startCode + Data([0x65, 0x88, 0x01, 0xAA])
        try await videoTransport.send(ReferenceWirePhone.avcConfigRecord(sps: spsH264, pps: ppsH264))
        try await videoTransport.send(
            try ReferenceWirePhone.sealedVideoRecord(idr, counter: 0, key: videoKey))

        let collected = try await collectFrames(
            from: frames, wantVideos: 1, wantAudios: 0, timeoutSeconds: 5)
        XCTAssertEqual(collected.videos.count, 1)
        XCTAssertEqual(collected.videos[0].codec, VideoCodec.h264)
        XCTAssertTrue(collected.videos[0].keyframe)

        let controlConnected = try await waitBounded(seconds: 2, "画面连上后记 control_connected") {
            notes.snapshot().contains { $0.topic == "carplay.iap2.control_connected" }
        }
        XCTAssertTrue(controlConnected)

        let emptyFeedback = try await phone.exchange(method: "POST", uri: "/feedback")
        XCTAssertEqual(emptyFeedback.statusCode, 200)
        XCTAssertTrue(emptyFeedback.body.isEmpty, "无活跃音频流时 /feedback 应回空 200")

        // 核对诊断中记录的请求顺序、加密状态与报文长度均与真实 iPhone 日志对齐（无 OPTIONS）。
        let requests = notes.snapshot().filter { $0.topic == "carplay.receiver.request" }
        let requestOrder = requests.map { "\($0["method"] ?? "") \($0["path"] ?? "")" }
        XCTAssertEqual(
            requestOrder,
            [
                "POST /pair-setup", "POST /pair-setup", "POST /pair-setup",
                "POST /pair-verify", "POST /pair-verify",
                "POST /auth-setup",
                "SETUP rtsp:",
                "GET /info",
                "RECORD rtsp:",
                "POST /command", "POST /command", "POST /command",
                "SETUP rtsp:",
                "POST /feedback",
            ])
        // 36 字节 UUID 标识下的 /pair-setup (6/457/159)、/pair-verify (37/125)、/auth-setup (33, enc=1)、空体 /feedback (0)。
        XCTAssertEqual(requests.prefix(6).compactMap { $0["in"] }, ["6", "457", "159", "37", "125", "33"])
        XCTAssertEqual(requests[5]["enc"], "1")
        XCTAssertEqual(requests.last?["in"], "0")
        XCTAssertEqual(requests.last?["out"], "0")

        let phase1SetupNote = try XCTUnwrap(
            notes.snapshot().first { $0.topic == "carplay.receiver.setup" && $0["asks"] == "ports" })
        XCTAssertEqual(phase1SetupNote["keys"], "17")

        let realOrderParamNote = try XCTUnwrap(
            notes.snapshot().first {
                $0.topic == "carplay.receiver.video" && $0["event"] == "parameterSets"
            })
        XCTAssertNil(realOrderParamNote["parse"])
        XCTAssertEqual(realOrderParamNote["codec"], "h264")
        XCTAssertEqual(realOrderParamNote["size"], "1920x1080")
        XCTAssertEqual(realOrderParamNote["asked"], "1920x1080")

        await source.stop()
    }

    // MARK: - 5. 重连变体：已认得的手机再次连入时仍从头跑 /pair-setup → /pair-verify（同钥不重写，换钥即更新）

    func testReconnectAlreadyKnownPhoneReRunsPairSetupOverRealPosixSockets() async throws {
        let fabric = PosixTransportFabric(connectTimeoutMillis: 3000, sendTimeoutMillis: 3000)
        let datagrams = PosixDatagramFabric()
        let clock = SystemClock()
        let random = SystemRandom()
        let storage = MemoryPairingStorage()

        // 预置已配对的 36 字节 UUID 手机档案（模拟已配对过的同一部手机随后重连）。
        let controller = CarPlayCrypto.generateEd25519()
        let controllerID = Data("12345678-1234-5678-9ABC-DEF012345678".utf8)
        let seedStore = CarPlayPairingIdentityStore(storage: storage, notes: nil)
        seedStore.onPairing(controllerID, controller.publicKey)
        let initialWriteCount = storage.writeCount

        let notes = RealSocketNotes()
        let loadedStore = CarPlayPairingIdentityStore(storage: storage, notes: notes)
        XCTAssertEqual(loadedStore.origin, .loaded)
        XCTAssertEqual(loadedStore.identity.knownControllers[controllerID], controller.publicKey)

        let ports = try await reserveFreePorts(count: 4, using: fabric)
        let config = loadedStore.configuration(
            from: CarPlaySameDeviceConfig(
                deviceName: "CastLink-RePair",
                controlEndpoint: TransportEndpoint("127.0.0.1:\(ports[0])"),
                mediaEndpoint: TransportEndpoint("127.0.0.1:\(ports[1])"),
                eventEndpoint: TransportEndpoint("127.0.0.1:\(ports[2])"),
                audioEndpoint: TransportEndpoint("127.0.0.1:\(ports[3])"),
                setupPIN: "3939"))

        let signer = DeterministicAuthSigner()
        let source = CarPlaySameDeviceSource.liveIAP2(
            identityStore: ImportedIdentityStub(),
            transport: RealSocketIAP2Host(),
            signer: signer,
            localAddress: "192.168.10.2",
            clock: clock,
            timings: IAP2SameDeviceActivator.Timings(
                synDelay: .milliseconds(10),
                sessionStartTimeout: .seconds(10),
                controlConnectTimeout: .seconds(15),
                startSessionRetryDelays: [.seconds(2)]),
            config: config,
            authSetup: CarPlayAuthSetupResponder(signer: signer).handler,
            onPairing: loadedStore.onPairing,
            notes: notes)

        let env = RuntimeEnv(
            clock: clock, random: random, fabric: fabric, datagrams: datagrams, notes: notes)
        let frames = try await source.start(prefer: .hd1080p30, env: env)
        defer { Task { await source.stop() } }

        // 1. 已认得的同一部手机带着同一把公钥重新走完整 /pair-setup ×3 → /pair-verify ×2 → /auth-setup → 真次序出首帧。
        let phone = try await ReferenceWirePhone.connect(
            to: TransportEndpoint("127.0.0.1:\(ports[0])"), fabric: fabric, proto: "RTSP/1.0")
        defer { Task { await phone.close() } }

        let (accID, accLTPK) = try await phone.performPairSetup(
            pin: "3939", controllerID: controllerID,
            controllerLTSK: controller.privateKey, controllerLTPK: controller.publicKey)
        XCTAssertEqual(accID, config.accessoryID)
        XCTAssertEqual(accLTPK, loadedStore.identity.publicKey)

        // 同一标识同一把公钥：表不变、不重落盘、不再记 carplay.pairing_identity.remembered。
        XCTAssertEqual(loadedStore.identity.knownControllers.count, 1)
        XCTAssertEqual(loadedStore.identity.knownControllers[controllerID], controller.publicKey)
        XCTAssertEqual(storage.writeCount, initialWriteCount)
        XCTAssertFalse(notes.snapshot().contains { $0.topic == "carplay.pairing_identity.remembered" })

        let secret = try await phone.performPairVerify(
            controllerID: controllerID, controllerLTSK: controller.privateKey, accessoryLTPK: accLTPK)
        try await phone.performAuthSetup(expectedCertificate: signer.certificateData) {
            challenge, signature in
            try signer.verify(challenge: challenge, signature: signature)
        }

        let phase1 = try await phone.setupPhase1(host: "127.0.0.1", phoneTimingPort: 0)
        guard case .integer(let eventPort)? = phase1["eventPort"], eventPort > 0 else {
            return XCTFail("Phase 1 应返回 eventPort")
        }
        let eventClient = try await ReferenceEventClient.connect(
            host: "127.0.0.1", port: Int(eventPort), secret: secret, fabric: fabric)
        defer { Task { await eventClient.close() } }
        let infoResp = try await phone.exchange(method: "GET", uri: "/info")
        XCTAssertEqual(infoResp.statusCode, 200)
        let recResp = try await phone.exchange(method: "RECORD", uri: "rtsp://127.0.0.1/1")
        XCTAssertEqual(recResp.statusCode, 200)

        let videoConnID: UInt64 = 0x5566_7788_1122_3344
        let phase2 = try await phone.setupStreams(
            host: "127.0.0.1", videoConnID: videoConnID, audioConnID: nil)
        let videoTransport = try await fabric.connect(
            to: TransportEndpoint("127.0.0.1:\(phase2.videoDataPort)"))
        defer { Task { await videoTransport.close() } }
        let videoKey = ReferenceWirePhone.streamKey(secret: secret, connectionID: videoConnID)
        let idr = startCode + Data([0x65, 0x88, 0x01, 0xAA])
        try await videoTransport.send(ReferenceWirePhone.avcConfigRecord(sps: spsH264, pps: ppsH264))
        try await videoTransport.send(
            try ReferenceWirePhone.sealedVideoRecord(idr, counter: 0, key: videoKey))

        let collected = try await collectFrames(
            from: frames, wantVideos: 1, wantAudios: 0, timeoutSeconds: 5)
        XCTAssertEqual(collected.videos.count, 1)
        XCTAssertTrue(collected.videos[0].keyframe)

        let requests = notes.snapshot().filter { $0.topic == "carplay.receiver.request" }
        XCTAssertEqual(requests.prefix(6).compactMap { $0["in"] }, ["6", "457", "159", "37", "125", "33"])
        XCTAssertEqual(requests[5]["enc"], "1")

        // 2. 同一 controllerID 换新密钥重配对（如手机重建配对档案）：应覆盖公钥、落盘并记 remembered saved=1。
        await phone.close()
        let rotatedController = CarPlayCrypto.generateEd25519()
        let phone2 = try await ReferenceWirePhone.connect(
            to: TransportEndpoint("127.0.0.1:\(ports[0])"), fabric: fabric, proto: "RTSP/1.0")
        defer { Task { await phone2.close() } }
        _ = try await phone2.performPairSetup(
            pin: "3939", controllerID: controllerID,
            controllerLTSK: rotatedController.privateKey, controllerLTPK: rotatedController.publicKey)
        _ = try await phone2.performPairVerify(
            controllerID: controllerID, controllerLTSK: rotatedController.privateKey,
            accessoryLTPK: loadedStore.identity.publicKey)

        XCTAssertEqual(loadedStore.identity.knownControllers.count, 1)
        XCTAssertEqual(loadedStore.identity.knownControllers[controllerID], rotatedController.publicKey)
        XCTAssertEqual(storage.writeCount, initialWriteCount + 1)
        XCTAssertTrue(
            notes.snapshot().contains {
                $0.topic == "carplay.pairing_identity.remembered"
                    && $0["controllers"] == "1" && $0["saved"] == "1"
            })

        await source.stop()
    }
}

// MARK: - 参考行为假手机（真实 TCP + 分片流式解帧）

private final class ReferenceWirePhone: @unchecked Sendable {
    private let transport: any Transport
    private var incoming: AsyncStream<Data>.AsyncIterator
    private var buffer = Data()
    private var cipher: HAPSecureSession?
    private let proto: String
    private var cseq = 0

    private init(transport: any Transport, proto: String) {
        self.transport = transport
        self.incoming = transport.incoming.makeAsyncIterator()
        self.proto = proto
    }

    static func connect(
        to endpoint: TransportEndpoint, fabric: PosixTransportFabric, proto: String
    ) async throws -> ReferenceWirePhone {
        let transport = try await fabric.connect(to: endpoint)
        return ReferenceWirePhone(transport: transport, proto: proto)
    }

    func close() async {
        await transport.close()
    }

    func exchange(
        method: String, uri: String, body: Data = Data(), contentType: String? = nil
    ) async throws -> RTSPMessage.Response {
        cseq += 1
        var lines = ["\(method) \(uri) \(proto)", "CSeq: \(cseq)", "User-Agent: AirPlay/855.31.1"]
        if let contentType { lines.append("Content-Type: \(contentType)") }
        if !body.isEmpty { lines.append("Content-Length: \(body.count)") }
        var raw = Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        raw.append(body)

        if let cipher {
            try await transport.send(try cipher.encrypt(raw))
        } else {
            try await transport.send(raw)
        }
        return try await readResponse()
    }

    func performAuthSetup(
        expectedCertificate: Data, verifySignature: (Data, Data) throws -> Bool
    ) async throws {
        let clientEphemeral = CarPlayCrypto.generateX25519()
        var reqBody = Data([0x01])
        reqBody.append(clientEphemeral.publicKey)
        let resp = try await exchange(
            method: "POST", uri: "/auth-setup", body: reqBody,
            contentType: "application/octet-stream")
        XCTAssertEqual(resp.statusCode, 200)

        let body = resp.body
        XCTAssertGreaterThanOrEqual(body.count, 40)
        let accPub = Data(body.prefix(32))
        let certLen = Int(be32(body, at: 32))
        XCTAssertEqual(certLen, expectedCertificate.count)
        let cert = Data(body[36..<(36 + certLen)])
        XCTAssertEqual(cert, expectedCertificate)
        let sigLenOffset = 36 + certLen
        let sigLen = Int(be32(body, at: sigLenOffset))
        let encSig = Data(body[(sigLenOffset + 4)..<(sigLenOffset + 4 + sigLen)])

        let shared = try CarPlayCrypto.x25519(
            privateKey: clientEphemeral.privateKey, peerPublicKey: accPub)
        let key = Data(CarPlayCrypto.sha1(Data("AES-KEY".utf8) + shared).prefix(16))
        let iv = Data(CarPlayCrypto.sha1(Data("AES-IV".utf8) + shared).prefix(16))
        let decryptedSig = try CarPlayCrypto.aes128CTR(key: key, iv: iv, data: encSig)
        let digest = CarPlayCrypto.sha256(accPub + clientEphemeral.publicKey)
        XCTAssertTrue(try verifySignature(digest, decryptedSig), "MFiSAP 解密后签名必须验签通过")
    }

    func performPairSetup(
        pin: String, controllerID: Data, controllerLTSK: Data, controllerLTPK: Data
    ) async throws -> (accessoryID: Data, accessoryLTPK: Data) {
        let ctrl = CarPlaySetupController(
            pin: pin, controllerID: controllerID,
            controllerLTSK: controllerLTSK, controllerLTPK: controllerLTPK)
        let m1 = TLV8.encode([
            TLV8.Item(type: PairingTLV.Kind.state, value: Data([PairingTLV.State.m1])),
            TLV8.Item(type: PairingTLV.Kind.method, value: Data([0])),
        ])
        let r2 = try await exchange(
            method: "POST", uri: "/pair-setup", body: m1, contentType: "application/pairing+tlv8")
        XCTAssertEqual(r2.statusCode, 200)
        let m2Items = try TLV8.decode(r2.body)
        let salt = try XCTUnwrap(TLV8.firstValue(PairingTLV.Kind.salt, in: m2Items))
        let bPub = try XCTUnwrap(TLV8.firstValue(PairingTLV.Kind.publicKey, in: m2Items))

        let m3Data = ctrl.respondM2(salt: salt, serverPublic: bPub)
        let m3 = TLV8.encode([
            TLV8.Item(type: PairingTLV.Kind.state, value: Data([PairingTLV.State.m3])),
            TLV8.Item(type: PairingTLV.Kind.publicKey, value: m3Data.clientPublic),
            TLV8.Item(type: PairingTLV.Kind.proof, value: m3Data.clientProof),
        ])
        let r4 = try await exchange(
            method: "POST", uri: "/pair-setup", body: m3, contentType: "application/pairing+tlv8")
        XCTAssertEqual(r4.statusCode, 200)

        let m5Enc = try ctrl.makeM5(sessionKey: m3Data.sessionKey)
        let m5 = TLV8.encode([
            TLV8.Item(type: PairingTLV.Kind.state, value: Data([PairingTLV.State.m5])),
            TLV8.Item(type: PairingTLV.Kind.encryptedData, value: m5Enc),
        ])
        let r6 = try await exchange(
            method: "POST", uri: "/pair-setup", body: m5, contentType: "application/pairing+tlv8")
        XCTAssertEqual(r6.statusCode, 200)
        let m6Items = try TLV8.decode(r6.body)
        let m6Enc = try XCTUnwrap(TLV8.firstValue(PairingTLV.Kind.encryptedData, in: m6Items))
        return try ctrl.verifyM6(sessionKey: m3Data.sessionKey, encrypted: m6Enc)
    }

    func performPairVerify(
        controllerID: Data, controllerLTSK: Data, accessoryLTPK: Data
    ) async throws -> Data {
        let verify = CarPlayVerifyController(
            controllerID: controllerID, controllerLTSK: controllerLTSK, accessoryLTPK: accessoryLTPK)
        let m1 = TLV8.encode([
            TLV8.Item(type: PairingTLV.Kind.state, value: Data([PairingTLV.State.m1])),
            TLV8.Item(type: PairingTLV.Kind.publicKey, value: verify.m1PublicKey),
        ])
        let r2 = try await exchange(
            method: "POST", uri: "/pair-verify", body: m1, contentType: "application/pairing+tlv8")
        XCTAssertEqual(r2.statusCode, 200)
        let m2Items = try TLV8.decode(r2.body)
        let aPub = try XCTUnwrap(TLV8.firstValue(PairingTLV.Kind.publicKey, in: m2Items))
        let m2Enc = try XCTUnwrap(TLV8.firstValue(PairingTLV.Kind.encryptedData, in: m2Items))

        let m3Enc = try verify.finish(accessoryPublicKey: aPub, encrypted: m2Enc)
        let m3 = TLV8.encode([
            TLV8.Item(type: PairingTLV.Kind.state, value: Data([PairingTLV.State.m3])),
            TLV8.Item(type: PairingTLV.Kind.encryptedData, value: m3Enc),
        ])
        let r4 = try await exchange(
            method: "POST", uri: "/pair-verify", body: m3, contentType: "application/pairing+tlv8")
        XCTAssertEqual(r4.statusCode, 200)

        let secret = try verify.sharedSecret(accessoryPublicKey: aPub)
        cipher = HAPSecureSession(
            sendKey: CarPlayReceiverControl.deriveControlKey(secret, info: "Control-Write-Encryption-Key"),
            recvKey: CarPlayReceiverControl.deriveControlKey(secret, info: "Control-Read-Encryption-Key"))
        return secret
    }

    func setupPhase1(host: String, phoneTimingPort: Int) async throws -> [String: BinaryPlist.Value] {
        try await setupPhase1(
            host: host,
            payload: [
                "timingPort": .integer(Int64(phoneTimingPort)),
                "timingProtocol": .string("NTP"),
                "et": .integer(32),
                "name": .string("iPhone"),
                "model": .string("iPhone0,0"),
                "sourceVersion": .string("855.31.1"),
            ])
    }

    func setupPhase1(
        host: String, payload: [String: BinaryPlist.Value]
    ) async throws -> [String: BinaryPlist.Value] {
        let body = try BinaryPlist.serialize(.dict(payload))
        let resp = try await exchange(
            method: "SETUP", uri: "rtsp://\(host)/1", body: body,
            contentType: CarPlayReceiverControl.plistType)
        XCTAssertEqual(resp.statusCode, 200)
        guard case .dict(let dict) = try BinaryPlist.parse(resp.body) else {
            throw ProtocolError.malformed("SETUP Phase 1 非字典")
        }
        return dict
    }

    struct StreamSetupResult {
        let videoDataPort: Int
        let audioDataPort: Int
        let audioControlPort: Int
        let echoedAudioConnID: UInt64?
    }

    func setupStreams(
        host: String, videoConnID: UInt64, audioConnID: UInt64?
    ) async throws -> StreamSetupResult {
        var list: [BinaryPlist.Value] = [
            .dict([
                "type": .integer(110),
                "streamConnectionID": .uint64(videoConnID),
                "latencyMs": .integer(50),
            ])
        ]
        if let audioConnID {
            list.append(
                .dict([
                    "type": .integer(100),
                    "streamConnectionID": .uint64(audioConnID),
                    "audioFormat": .integer(32768),
                    "audioType": .string("media"),
                    "ct": .integer(1),
                    "spf": .integer(480),
                    "sr": .integer(48000),
                ]))
        }
        let resp = try await exchange(
            method: "SETUP", uri: "rtsp://\(host)/1",
            body: try BinaryPlist.serialize(.dict(["streams": .array(list)])),
            contentType: CarPlayReceiverControl.plistType)
        XCTAssertEqual(resp.statusCode, 200)
        guard case .dict(let dict) = try BinaryPlist.parse(resp.body),
            case .array(let streams)? = dict["streams"]
        else { throw ProtocolError.malformed("SETUP Phase 2 缺 streams") }

        var videoDataPort = 0
        var audioDataPort = 0
        var audioControlPort = 0
        var echoedAudioConnID: UInt64?
        for item in streams {
            guard case .dict(let s) = item, case .integer(let type)? = s["type"] else { continue }
            if type == 110, case .integer(let p)? = s["dataPort"] {
                videoDataPort = Int(p)
            } else if type == 100 {
                if case .integer(let p)? = s["dataPort"] { audioDataPort = Int(p) }
                if case .integer(let p)? = s["controlPort"] { audioControlPort = Int(p) }
                echoedAudioConnID = s["streamConnectionID"]?.bits64
            }
        }
        return StreamSetupResult(
            videoDataPort: videoDataPort, audioDataPort: audioDataPort,
            audioControlPort: audioControlPort, echoedAudioConnID: echoedAudioConnID)
    }

    private func readResponse() async throws -> RTSPMessage.Response {
        while true {
            if let parsed = try parseResponseFromBuffer() {
                return parsed
            }
            let chunk = try await withBoundedTimeout(seconds: 3) { await self.incoming.next() }
            guard let chunk else { throw ProtocolError.malformed("对端过早关闭控制连接") }
            if let cipher {
                for frame in try cipher.pushInbound(chunk) {
                    buffer.append(frame)
                }
            } else {
                buffer.append(chunk)
            }
        }
    }

    private func parseResponseFromBuffer() throws -> RTSPMessage.Response? {
        if let (response, consumed) = try RTSPMessage.parseResponse(buffer) {
            buffer.removeSubrange(buffer.startIndex..<(buffer.startIndex + consumed))
            return response
        }
        return nil
    }

    static func streamKey(secret: Data, connectionID: UInt64) -> Data {
        CarPlayCrypto.hkdfSHA512(
            ikm: secret, salt: Data("DataStream-Salt\(connectionID)".utf8),
            info: Data("DataStream-Output-Encryption-Key".utf8), count: 32)
    }

    static func avcConfigRecord(sps: Data, pps: Data) -> Data {
        var avcC = Data([1, sps[1], sps[2], sps[3], 0xFF, 0xE1])
        avcC += Data([0, UInt8(sps.count)]) + sps
        avcC += Data([1, 0, UInt8(pps.count)]) + pps
        var header = Data(count: 128)
        header[4] = 1
        header.replaceSubrange(0..<4, with: le32(avcC.count))
        return header + avcC
    }

    static func hvcConfigRecord(vps: Data, sps: Data, pps: Data) -> Data {
        var hvcC = Data(count: 23)
        hvcC[0] = 1
        hvcC[21] = 0xFF  // lengthSizeMinusOne = 3 (4-byte NAL length)
        hvcC[22] = 3  // 3 arrays: VPS, SPS, PPS
        func appendArray(type: UInt8, nal: Data) {
            hvcC.append(type)
            hvcC.append(contentsOf: [0x00, 0x01])
            hvcC.append(contentsOf: [UInt8((nal.count >> 8) & 0xFF), UInt8(nal.count & 0xFF)])
            hvcC.append(nal)
        }
        appendArray(type: 32, nal: vps)
        appendArray(type: 33, nal: sps)
        appendArray(type: 34, nal: pps)

        var header = Data(count: 128)
        header[4] = 1
        header.replaceSubrange(0..<4, with: le32(hvcC.count))
        return header + hvcC
    }

    static func sealedVideoRecord(_ annexB: Data, counter: UInt64, key: Data) throws -> Data {
        var header = Data(count: 128)
        header[4] = 0
        header.replaceSubrange(0..<4, with: le32(annexB.count + 16))
        var nonce = Data(count: 4)
        nonce.append(le64(counter))
        let (ct, tag) = try CarPlayCrypto.chachaPolySeal(
            key: key, nonce: nonce, aad: header, plaintext: annexB)
        return header + ct + tag
    }

    static func encryptedAudioRTP(
        _ pcm: Data, seq: UInt16, timestamp: UInt32, ssrc: UInt32, counter: UInt64, key: Data
    ) throws -> Data {
        var rtpHeader = Data([0x80, 0x60])
        rtpHeader.append(contentsOf: [UInt8(seq >> 8), UInt8(seq & 0xFF)])
        rtpHeader.append(contentsOf: be32Bytes(timestamp))
        rtpHeader.append(contentsOf: be32Bytes(ssrc))
        let nonceTail = le64(counter)
        let nonce = Data(count: 4) + nonceTail
        let aad = Data(rtpHeader[4..<12])
        let (ct, tag) = try CarPlayCrypto.chachaPolySeal(
            key: key, nonce: nonce, aad: aad, plaintext: pcm)
        return rtpHeader + ct + tag + nonceTail
    }
}

// MARK: - 真实 TCP 事件通道客户端（收接收端下发 HID 命令并回 200 OK）

private final class ReferenceEventClient: @unchecked Sendable {
    private let transport: any Transport
    private var readerTask: Task<Void, Never>?
    private let lock = NSLock()
    private var received: [BinaryPlist.Value] = []

    private init(transport: any Transport, cipher: HAPSecureSession) {
        self.transport = transport
        self.readerTask = Task { [weak self] in
            var buf = Data()
            for await chunk in transport.incoming {
                guard let self else { break }
                guard let frames = try? cipher.pushInbound(chunk) else { break }
                for f in frames { buf.append(f) }
                while let (req, consumed) = try? RTSPMessage.parseRequest(buf) {
                    buf.removeSubrange(buf.startIndex..<(buf.startIndex + consumed))
                    if let plist = try? BinaryPlist.parse(req.body) {
                        self.lock.withLock { self.received.append(plist) }
                    }
                    let cseq = req.headers["CSeq"] ?? "1"
                    let ok = Data("RTSP/1.0 200 OK\r\nCSeq: \(cseq)\r\nContent-Length: 0\r\n\r\n".utf8)
                    if let enc = try? cipher.encrypt(ok) {
                        try? await transport.send(enc)
                    }
                }
            }
        }
    }

    static func connect(
        host: String, port: Int, secret: Data, fabric: PosixTransportFabric
    ) async throws -> ReferenceEventClient {
        let transport = try await fabric.connect(to: TransportEndpoint("\(host):\(port)"))
        let cipher = HAPSecureSession(
            sendKey: CarPlayCrypto.hkdfSHA512(
                ikm: secret, salt: Data("Events-Salt".utf8),
                info: Data("Events-Read-Encryption-Key".utf8), count: 32),
            recvKey: CarPlayCrypto.hkdfSHA512(
                ikm: secret, salt: Data("Events-Salt".utf8),
                info: Data("Events-Write-Encryption-Key".utf8), count: 32))
        return ReferenceEventClient(transport: transport, cipher: cipher)
    }

    func waitForCommands(count: Int, timeoutSeconds: Double) async throws -> [BinaryPlist.Value] {
        let ok = try await waitBounded(seconds: timeoutSeconds, "等待事件通道命令") {
            self.lock.withLock { self.received.count >= count }
        }
        XCTAssertTrue(ok)
        return lock.withLock { received }
    }

    func close() async {
        readerTask?.cancel()
        await transport.close()
    }
}

// MARK: - 测试支撑

private func reserveFreePorts(count: Int, using fabric: PosixTransportFabric) async throws -> [Int] {
    var listeners: [any TransportListener] = []
    defer {
        for listener in listeners {
            Task { await listener.close() }
        }
    }
    var ports: [Int] = []
    for _ in 0..<count {
        let listener = try fabric.listen(on: TransportEndpoint("127.0.0.1:0"))
        listeners.append(listener)
        ports.append(Int(listener.port))
    }
    for listener in listeners {
        await listener.close()
    }
    listeners.removeAll()
    return ports
}

private struct CollectedMedia {
    let videos: [VideoFrame]
    let audios: [AudioFrame]
}

private func collectFrames(
    from stream: AsyncStream<MediaFrame>, wantVideos: Int, wantAudios: Int, timeoutSeconds: Double
) async throws -> CollectedMedia {
    try await withBoundedTimeout(seconds: timeoutSeconds) {
        var videos: [VideoFrame] = []
        var audios: [AudioFrame] = []
        var it = stream.makeAsyncIterator()
        while (videos.count < wantVideos || audios.count < wantAudios), let frame = await it.next() {
            switch frame {
            case .video(let v): videos.append(v)
            case .audio(let a): audios.append(a)
            case .meta: break
            }
        }
        return CollectedMedia(videos: videos, audios: audios)
    }
}

private func receiveMatchingDatagram(
    from socket: any DatagramSocket, timeoutSeconds: Double,
    where predicate: @escaping @Sendable (DatagramPacket) -> Bool
) async throws -> DatagramPacket? {
    try await withBoundedTimeout(seconds: timeoutSeconds) {
        for await pkt in socket.incoming {
            if predicate(pkt) { return pkt }
        }
        return nil
    }
}

private func waitBounded(
    seconds: Double, _ label: String, condition: @escaping @Sendable () async -> Bool
) async throws -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if await condition() { return true }
        try await Task.sleep(nanoseconds: 10_000_000)
    }
    return await condition()
}

private struct TestTimeoutError: Error {}

private func withBoundedTimeout<T: Sendable>(
    seconds: Double, operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await operation() }
        group.addTask {
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            throw TestTimeoutError()
        }
        guard let result = try await group.next() else { throw TestTimeoutError() }
        group.cancelAll()
        return result
    }
}

private func le32(_ value: Int) -> Data {
    var v = UInt32(value).littleEndian
    return Data(bytes: &v, count: 4)
}

private func hexBytes(_ hex: String) -> Data {
    var out = Data()
    out.reserveCapacity(hex.count / 2)
    var index = hex.startIndex
    while index < hex.endIndex {
        let next = hex.index(index, offsetBy: 2)
        out.append(UInt8(hex[index..<next], radix: 16) ?? 0)
        index = next
    }
    return out
}

private func le64(_ value: UInt64) -> Data {
    var v = value.littleEndian
    return Data(bytes: &v, count: 8)
}

private func be32Bytes(_ value: UInt32) -> [UInt8] {
    [
        UInt8((value >> 24) & 0xFF), UInt8((value >> 16) & 0xFF),
        UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF),
    ]
}

private func be32(_ data: Data, at offset: Int) -> UInt32 {
    let i = data.startIndex + offset
    return (UInt32(data[i]) << 24) | (UInt32(data[i + 1]) << 16)
        | (UInt32(data[i + 2]) << 8) | UInt32(data[i + 3])
}

private struct ImportedIdentityStub: CarPlayIdentityStore {
    var status: CarPlayIdentityStatus { .imported(Date(timeIntervalSince1970: 1_700_000_000)) }
    var mountConfig: CarPlayIdentityMountConfig { CarPlayIdentityMountConfig() }
}

private final class StaticLocalAddresses: LocalAddressProvider, Sendable {
    private let list: [LocalAddress]
    init(_ list: [LocalAddress]) { self.list = list }
    func currentAddresses() -> [LocalAddress] { list }
}

private final class MemoryPairingStorage: CarPlayPairingIdentityStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?
    private var writes = 0
    var writeCount: Int { lock.withLock { writes } }
    func read() throws -> Data? { lock.withLock { data } }
    func write(_ record: Data) throws {
        lock.withLock {
            data = record
            writes += 1
        }
    }
}

private final class RealSocketNotes: DiagnosticNotes, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [DiagnosticNote] = []
    func record(_ note: DiagnosticNote) { lock.withLock { items.append(note) } }
    func snapshot() -> [DiagnosticNote] { lock.withLock { items } }
}

private struct DeterministicAuthSigner: CarPlayAuthSigner, Sendable {
    let certificateData = Data(repeating: 0x30, count: 64)
    private let keyPair = CarPlayCrypto.generateEd25519()

    func certificateChain() throws -> Data { certificateData }
    func sign(challenge: Data) throws -> Data {
        try CarPlayCrypto.ed25519Sign(privateKey: keyPair.privateKey, message: challenge)
    }
    func verify(challenge: Data, signature: Data) throws -> Bool {
        CarPlayCrypto.ed25519Verify(
            publicKey: keyPair.publicKey, message: challenge, signature: signature)
    }
}

private actor RealSocketIAP2Host: IAP2ByteTransport {
    private var continuation: AsyncStream<Data>.Continuation?
    private var decoder = IAP2LinkDecoder()
    private var hostSeq: UInt8 = 0x20
    private var identificationMessage: IAP2ControlMessage?
    private var startSessionMessage: IAP2ControlMessage?

    func start(identifier: String, transportType: UInt8) async throws -> AsyncStream<Data> {
        let (stream, cont) = AsyncStream<Data>.makeStream()
        self.continuation = cont
        return stream
    }

    func send(_ bytes: Data) async throws {
        for event in try decoder.append(bytes) {
            switch event {
            case .presence:
                continuation?.yield(IAP2LinkPacket.presence)
            case .packet(let pkt):
                if (pkt.control & IAP2LinkPacket.Control.syn) != 0 {
                    let syn = try IAP2LinkPacket(
                        control: IAP2LinkPacket.Control.syn, sequence: nextSeq(),
                        acknowledgement: pkt.sequence, session: 0,
                        payload: IAP2AccessoryMessages.initialSYNPayload
                    ).encoded()
                    continuation?.yield(syn)
                    try sendHostMessage(IAP2ControlMessage(id: IAP2AccessoryMessages.requestCertificate))
                } else if !pkt.payload.isEmpty {
                    let msg = try IAP2ControlMessage.decode(pkt.payload)
                    switch msg.id {
                    case IAP2AccessoryMessages.certificateResponse:
                        try sendHostMessage(
                            IAP2ControlMessage(
                                id: IAP2AccessoryMessages.requestChallenge,
                                parameters: [IAP2ControlParam(id: 0, value: Data(repeating: 0xAA, count: 20))]
                            ))
                    case IAP2AccessoryMessages.challengeResponse:
                        try sendHostMessage(
                            IAP2ControlMessage(id: IAP2AccessoryMessages.authenticationSucceeded))
                        try sendHostMessage(
                            IAP2ControlMessage(id: IAP2AccessoryMessages.startIdentification))
                    case IAP2AccessoryMessages.identificationInformation:
                        identificationMessage = msg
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
                        startSessionMessage = msg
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

    func receivedIdentification() -> IAP2ControlMessage? { identificationMessage }
    func receivedStartSession() -> IAP2ControlMessage? { startSessionMessage }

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
