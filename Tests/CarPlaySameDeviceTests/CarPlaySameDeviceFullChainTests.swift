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
import RTSPMessage
import TLV8
import XCTest

@testable import Simulation

/// 实验性本机 CarPlay 全链路仿真与故障注入测试。
///
/// 串联 iAP2 状态机（`IAP2SameDeviceActivator` + `CarPlayAuthSigner` + `IAP2ByteTransport`）
/// → 控制面 `CarPlayReceiverControl`（带 `/auth-setup` 回调槽）
/// → `CarPlaySameDeviceSource.liveIAP2`（`observeReceiver` 自动取消 45 s 控制超时 + 事件通道诊断）
/// → `VirtualCarPlayPhone`（H.264 视频帧 + 全部 `InputEvent` 回注 + 二次重拨续传）
/// → `CarPlayMediaTiming` + `CarPlayUDPAudioReceiver`（UDP 时钟同步 + 加密 RTP 音频解码 + plist 反馈）。
final class CarPlaySameDeviceFullChainTests: XCTestCase {
    private let sps = Data([0x67, 0x42, 0x00, 0x1F, 0xAB])
    private let pps = Data([0x68, 0xCE, 0x3C, 0x80])
    private let startCode = Data([0, 0, 0, 1])

    // MARK: - 1. 完整端到端：iAP2 认证 → /auth-setup → 视频帧 → UDP 音频+时钟 → 触控回注 → 自动取消 45s 超时

    func testFullChainIAP2AuthSetupVideoAudioTouchAndAutoCancelControlTimeout() async throws {
        let clock = VirtualClock()
        let fabric = InMemoryFabric()
        let directory = InMemoryServiceDirectory()
        let datagramNet = InMemoryDatagramNetwork()
        let receiverDatagrams = datagramNet.host("192.168.43.2")
        let phoneDatagrams = datagramNet.host("192.168.43.1")
        let phoneTimingSocket = try phoneDatagrams.bind(port: 0, options: DatagramOptions())
        let phoneAudioSocket = try phoneDatagrams.bind(port: 0, options: DatagramOptions())

        let iap2Host = ScriptedIAP2Host()
        let signer = FullChainStubSigner()
        let notes = FullChainNotes()

        let env = RuntimeEnv(
            clock: clock, random: DeterministicRandom(), fabric: fabric,
            serviceBrowser: directory, serviceAdvertiser: directory,
            datagrams: receiverDatagrams, notes: notes)

        let accessory = CarPlayCrypto.generateEd25519()
        let controller = CarPlayCrypto.generateEd25519()
        let controllerID = Data("iphone-full-chain".utf8)
        let wifi = try IAP2WiFiParameters(ssid: "CarAP", password: "password123", channel: 36)

        let config = CarPlaySameDeviceConfig(
            deviceName: "CastLink-FullChain",
            accessoryLTSK: accessory.privateKey,
            accessoryLTPK: accessory.publicKey,
            knownControllers: [controllerID: controller.publicKey])

        let source = CarPlaySameDeviceSource.liveIAP2(
            identityStore: FullChainIdentityStore(),
            transport: iap2Host,
            signer: signer,
            localAddress: "192.168.43.2",
            wifi: wifi,
            clock: clock,
            config: config,
            notes: notes)

        // Step 1：启动源，拨钟 100 ms 跑完 iAP2（Presence → SYN → 0xAA00/01 → 0xAA02/03 → 0xAA05 → 0x1D00/01 → 0x1D02 → 0x4300 → 0x4301）。
        let frames = try await source.start(prefer: .hd1080p30, env: env)
        clock.advance(by: .milliseconds(100))
        let gotStartSession = await waitUntil { await iap2Host.receivedStartSession() != nil }
        XCTAssertTrue(gotStartSession, "iAP2 握手应走完并发出 0x4301")

        // Step 2：验证控制面 /auth-setup 回调槽（测试兼容的验证前鉴权顺序；真机实测将该请求排在 pair-verify 之后）。
        let verifyCrypto = CarPlayVerifyCrypto(
            accessoryID: config.accessoryID, accessoryLTSK: accessory.privateKey,
            knownControllers: [controllerID: controller.publicKey])
        let setupCrypto = CarPlaySetupCrypto(
            pin: config.setupPIN, accessoryID: config.accessoryID,
            accessoryLTSK: accessory.privateKey, accessoryLTPK: accessory.publicKey)
        let control = CarPlayReceiverControl(
            pairSetup: PairSetupServer(crypto: setupCrypto),
            pairVerify: PairVerifyServer(crypto: verifyCrypto),
            verifyCrypto: verifyCrypto,
            handlers: CarPlayReceiverControl.Handlers(authSetup: { body in
                try signer.sign(challenge: body)
            }))
        var authHeaders = RTSPHeaders()
        authHeaders.set("CSeq", "1")
        let authReq = RTSPMessage.encode(
            RTSPMessage.Request(
                method: "POST", uri: "/auth-setup", headers: authHeaders,
                body: Data([0x0A, 0x0B, 0x0C])))
        let authReply = try control.receive(authReq)
        XCTAssertTrue(control.authSetupCompleted)
        XCTAssertFalse(authReply.isEmpty)

        // Step 3：仿真手机接入并推 H.264 视频帧。
        let phone = VirtualCarPlayPhone(
            controllerID: controllerID, controllerLTSK: controller.privateKey,
            accessoryLTPK: accessory.publicKey, streamConnectionID: 101)
        let idr = startCode + Data([0x65, 0x88, 0x01])
        let delta = startCode + Data([0x41, 0x9A, 0x02])
        _ = try await phone.project(
            env: env, host: "carplay-receiver", sps: sps, pps: pps, frames: [idr, delta])

        var videoFrames: [VideoFrame] = []
        let frameInbox = CarPlayTestStreamInbox(frames)
        defer { frameInbox.cancel() }
        while videoFrames.count < 2 {
            let frame = try await frameInbox.next(description: "全链第 \(videoFrames.count + 1) 帧视频")
            if case .video(let video) = frame { videoFrames.append(video) }
        }
        // 开流时那份参数集不单独成帧（它不是画面）；第一帧就是带着参数集的关键帧。
        XCTAssertEqual(videoFrames.count, 2)
        XCTAssertEqual(videoFrames[0].annexB, startCode + sps + startCode + pps + idr)
        XCTAssertTrue(videoFrames[0].keyframe)
        XCTAssertFalse(videoFrames[1].keyframe)

        // Step 4：observeReceiver 收到 callStarted/videoStarted 后已自动取消 45 s 控制超时；
        // 再拨钟 60 秒源仍存活，且触控/按键/旋钮/Siri/昼夜/关键帧全部透传到达手机。
        let sawCallStarted = await waitUntil {
            notes.snapshot().contains { $0.topic == "carplay.same_device.call_started" }
        }
        XCTAssertTrue(sawCallStarted)
        XCTAssertTrue(
            notes.snapshot().contains {
                $0.topic == "carplay.same_device.first_video_frame" && $0["keyframe"] == "1"
            }, "首帧视频应记一笔诊断")
        clock.advance(by: .seconds(60))
        let stoppedAfter60s = await iap2Host.stopCount()
        XCTAssertEqual(stoppedAfter60s, 0, "控制口连上后 45 s 超时应已自动取消")

        let opened = await phone.commands.waitForOpenings(1)
        XCTAssertTrue(opened)
        await source.inject(.touch(TouchEvent(phase: .began, point: NormalizedPoint(x: 0.5, y: 0.5))))
        await source.inject(.key(KeyEvent(.home)))
        await source.inject(.rotary(RotaryEvent(.stepCW)))
        await source.inject(.siri(SiriEvent(.invoke)))
        await source.inject(.nightMode(true))
        await source.inject(.keyframeRequest)
        let gotAllInputs = await phone.commands.waitForCount(9)
        XCTAssertTrue(gotAllInputs)
        let fullChainReceived = await phone.commands.received
        XCTAssertTrue(
            fullChainReceived.contains {
                guard case .dict(let fields) = $0 else { return false }
                return fields["type"] == .string("forceKeyFrame")
            })

        // Step 5：UDP 时钟同步 + UDP RTP 音频解码转 16-bit LE PCM + BinaryPlist 反馈。
        let timing = try CarPlayMediaTiming(
            datagrams: receiverDatagrams, clock: clock,
            peer: DatagramEndpoint(host: "192.168.43.1", port: phoneTimingSocket.localPort),
            originUnixSeconds: 1_700_000_000)
        await timing.start()

        let audioSecret = Data(repeating: 0x33, count: 32)
        let pcmFormat = try CarPlayAudioFormat(bits: 32768)  // 48 kHz 双声道 LPCM
        let audioReceiver = try CarPlayUDPAudioReceiver(
            datagrams: receiverDatagrams,
            sharedSecret: audioSecret,
            peerHost: "192.168.43.1",
            streamType: 102,
            audioType: "media",
            connectionID: 505,
            format: pcmFormat)
        let audioStream = await audioReceiver.start()
        let pcmSamples = Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08])
        let rtpPacket = try sealDownlinkAudio(
            secret: audioSecret, connectionID: 505, seq: 1, timestamp: 960, nonce: 1,
            payload: pcmSamples)
        try await phoneAudioSocket.send(
            rtpPacket, to: DatagramEndpoint(host: "192.168.43.2", port: audioReceiver.dataPort))

        let audioInbox = CarPlayTestStreamInbox(audioStream)
        defer { audioInbox.cancel() }
        let audioFrame = try await audioInbox.next(description: "UDP 解码音频帧")
        XCTAssertEqual(audioFrame.encoding, .pcm)
        XCTAssertEqual(audioFrame.sampleRate, 48000)
        XCTAssertEqual(audioFrame.channels, 2)
        // 线上大端 L16 [0x01, 0x02, ...] 经 CarPlayWirePCMDecoder 换序为 16-bit 小端交错 PCM。
        XCTAssertEqual(audioFrame.payload, Data([0x02, 0x01, 0x04, 0x03, 0x06, 0x05, 0x08, 0x07]))

        let ntpNow = await timing.currentNTPTimestamp()
        let feedbackPlist = await audioReceiver.feedback(ntpTimestamp: ntpNow).toBinaryPlist()
        guard case .dict(let fbDict) = feedbackPlist else {
            return XCTFail("feedback 应为 plist 字典")
        }
        XCTAssertEqual(fbDict["type"], .integer(102))
        XCTAssertEqual(fbDict["sampleRate"], .integer(48000))
        XCTAssertEqual(fbDict["sampleTime"], .integer(960))
        XCTAssertEqual(fbDict["streamConnectionID"], .integer(505))

        // Step 6：全部停止并断言零残留（含 source 内部由 CarPlayMediaHooks 创建的 timing UDP 套接字）。
        await audioReceiver.stop()
        await timing.stop()
        await phoneTimingSocket.close()
        await phoneAudioSocket.close()

        await source.stop()
        XCTAssertEqual(datagramNet.activeSocketCount, 0)
        let finalStops = await iap2Host.stopCount()
        XCTAssertEqual(finalStops, 1)
    }

    // MARK: - 2. 故障注入：iAP2 认证被拒（0xAA04）触发整条源干净收尾与撤广告

    func testFullChainIAP2AuthRejectedTearsDownSourceAndWithdrawsBonjour() async throws {
        let clock = VirtualClock()
        let fabric = InMemoryFabric()
        let directory = InMemoryServiceDirectory()
        let iap2Host = ScriptedIAP2Host(rejectAuth: true)
        let notes = FullChainNotes()

        let env = RuntimeEnv(
            clock: clock, random: DeterministicRandom(), fabric: fabric,
            serviceBrowser: directory, serviceAdvertiser: directory, notes: notes)

        let source = CarPlaySameDeviceSource.liveIAP2(
            identityStore: FullChainIdentityStore(),
            transport: iap2Host,
            signer: FullChainStubSigner(),
            localAddress: "192.168.43.2",
            clock: clock,
            config: CarPlaySameDeviceConfig(deviceName: "CastLink-Reject"),
            notes: notes)

        let frames = try await source.start(prefer: .hd1080p30, env: env)
        clock.advance(by: .milliseconds(100))

        // 认证被拒后，帧流应自动结束且撤销 Bonjour 广告与 iAP2 端点。
        for await _ in frames {}

        let hostStops = await iap2Host.stopCount()
        XCTAssertEqual(hostStops, 1)
        XCTAssertTrue(
            notes.snapshot().contains { $0.topic == "carplay.same_device.activator_ended" },
            "应记录 activator 异常结束诊断")
    }

    // MARK: - 3. 故障注入：第 1 通断开后第 2 通重拨不断帧流（验证 CallDesk + SameDeviceSource 联动）

    func testFullChainSurvivesSecondCallReconnectWithoutClosingStream() async throws {
        let clock = VirtualClock()
        let fabric = InMemoryFabric()
        let iap2Host = ScriptedIAP2Host()
        let env = RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: fabric)

        let accessory = CarPlayCrypto.generateEd25519()
        let controller = CarPlayCrypto.generateEd25519()
        let controllerID = Data("iphone-redial".utf8)
        let config = CarPlaySameDeviceConfig(
            accessoryLTSK: accessory.privateKey,
            accessoryLTPK: accessory.publicKey,
            knownControllers: [controllerID: controller.publicKey])

        let source = CarPlaySameDeviceSource.liveIAP2(
            identityStore: FullChainIdentityStore(),
            transport: iap2Host,
            signer: FullChainStubSigner(),
            localAddress: "192.168.43.2",
            clock: clock,
            config: config)

        let frames = try await source.start(prefer: .hd1080p30, env: env)
        clock.advance(by: .milliseconds(100))
        let requested = await waitUntil { await iap2Host.receivedStartSession() != nil }
        XCTAssertTrue(requested)

        let frameInbox = CarPlayTestStreamInbox(frames)
        defer { frameInbox.cancel() }

        // 第 1 通：推 1 帧 IDR 后断开媒体连接。
        let phone1 = VirtualCarPlayPhone(
            controllerID: controllerID, controllerLTSK: controller.privateKey,
            accessoryLTPK: accessory.publicKey, streamConnectionID: 1)
        let idr1 = startCode + Data([0x65, 0x11])
        _ = try await phone1.project(
            env: env, host: "carplay-receiver", sps: sps, pps: pps, frames: [idr1])

        var firstBatch: [VideoFrame] = []
        while firstBatch.count < 1 {
            let frame = try await frameInbox.next(description: "第 1 通第 \(firstBatch.count + 1) 帧")
            if case .video(let video) = frame { firstBatch.append(video) }
        }
        // 接收端交出的关键帧带着开流时那份参数集（下游解码器重建后的第一帧得能从头解）；参数集
        // 自己不单独成帧。
        XCTAssertEqual(firstBatch[0].annexB, startCode + sps + startCode + pps + idr1)

        // 第 2 通：模拟来电/锁屏后重新拨入，同一条帧流继续出新帧并接触控。
        let phone2 = VirtualCarPlayPhone(
            controllerID: controllerID, controllerLTSK: controller.privateKey,
            accessoryLTPK: accessory.publicKey, streamConnectionID: 2)
        let idr2 = startCode + Data([0x65, 0x22])
        _ = try await phone2.project(
            env: env, host: "carplay-receiver", sps: sps, pps: pps, frames: [idr2])

        var secondBatch: [VideoFrame] = []
        while secondBatch.count < 1 {
            let frame = try await frameInbox.next(description: "第 2 通第 \(secondBatch.count + 1) 帧")
            if case .video(let video) = frame { secondBatch.append(video) }
        }
        XCTAssertEqual(secondBatch[0].annexB, startCode + sps + startCode + pps + idr2)

        await source.inject(.key(KeyEvent(.play)))
        let gotPlay = await phone2.commands.waitForCount(2)  // 按下 + 松开
        XCTAssertTrue(gotPlay)

        await source.stop()
    }

    // MARK: - 4. 空 peerHost 放开过滤 + Feedback.toBinaryPlist 校验

    func testUDPAudioReceiverWithEmptyPeerHostAcceptsDatagramAndEncodesPlist() async throws {
        let network = InMemoryDatagramNetwork()
        let receiverHost = network.host("192.168.43.2")
        let senderSocket = try network.host("10.0.0.5").bind(port: 0, options: DatagramOptions())
        let secret = Data(repeating: 0x55, count: 32)
        let pcm = try CarPlayAudioFormat(bits: 32768)

        let receiver = try CarPlayUDPAudioReceiver(
            datagrams: receiverHost,
            sharedSecret: secret,
            peerHost: "",
            streamType: 101,
            audioType: "alert",
            connectionID: 12,
            format: pcm)

        let stream = await receiver.start()
        let packet = try sealDownlinkAudio(
            secret: secret, connectionID: 12, seq: 1, timestamp: 480, nonce: 1,
            payload: Data([0xAA, 0xBB, 0xCC, 0xDD]))
        try await senderSocket.send(
            packet, to: DatagramEndpoint(host: "192.168.43.2", port: receiver.dataPort))

        let inbox = CarPlayTestStreamInbox(stream)
        defer { inbox.cancel() }
        let frame = try await inbox.next(description: "空 peerHost 音频帧")
        XCTAssertEqual(frame.payload, Data([0xBB, 0xAA, 0xDD, 0xCC]))

        let plist = await receiver.feedback(ntpTimestamp: 12345).toBinaryPlist()
        guard case .dict(let dict) = plist else { return XCTFail("应为 plist 字典") }
        XCTAssertEqual(dict["type"], .integer(101))
        XCTAssertEqual(dict["sampleTime"], .integer(480))
        XCTAssertEqual(dict["timestamp"], .integer(12345))

        await receiver.stop()
        await senderSocket.close()
        XCTAssertEqual(network.activeSocketCount, 0)
    }

    /// `/feedback` 里的时间戳和流号都是会用到最高位的无符号数（NTP 秒数现在恒不小于 2^31，流号是随机的）：
    /// 不小于 2^63 的照参考实现的写法写成 16 字节的正数，不是 8 字节的负数。
    func testFeedbackWritesNumbersWithTheTopBitSetAsSixteenByteIntegers() async throws {
        let network = InMemoryDatagramNetwork()
        let receiverHost = network.host("192.168.43.2")
        let senderSocket = try network.host("10.0.0.5").bind(port: 0, options: DatagramOptions())
        let secret = Data(repeating: 0x55, count: 32)
        let connectionID: UInt64 = 0xF123_4567_89AB_CDEF
        let ntp: UInt64 = 0xECD1_2345_0000_0002

        let receiver = try CarPlayUDPAudioReceiver(
            datagrams: receiverHost, sharedSecret: secret, peerHost: "", streamType: 101, audioType: "alert",
            connectionID: connectionID, format: try CarPlayAudioFormat(bits: 32768))
        let stream = await receiver.start()
        let packet = try sealDownlinkAudio(
            secret: secret, connectionID: connectionID, seq: 1, timestamp: 480, nonce: 1,
            payload: Data([0xAA, 0xBB, 0xCC, 0xDD]))
        try await senderSocket.send(
            packet, to: DatagramEndpoint(host: "192.168.43.2", port: receiver.dataPort))
        let inbox = CarPlayTestStreamInbox(stream)
        defer { inbox.cancel() }
        _ = try await inbox.next(description: "高置位 feedback 前的音频帧")

        let plist = await receiver.feedback(ntpTimestamp: ntp).toBinaryPlist()
        guard case .dict(let dict) = plist else { return XCTFail("应为 plist 字典") }
        XCTAssertEqual(dict["timestamp"], .unsigned(ntp))
        XCTAssertEqual(dict["streamConnectionID"], .unsigned(connectionID))
        XCTAssertEqual(dict["sampleTime"], .integer(480))

        // 线上的字节：0x14 加 16 个字节，高 8 字节全 0。
        let wire = try BinaryPlist.serialize(plist)
        let zeros = [UInt8](repeating: 0, count: 8)
        XCTAssertNotNil(
            wire.range(of: Data([0x14] + zeros + [0xEC, 0xD1, 0x23, 0x45, 0x00, 0x00, 0x00, 0x02])))
        XCTAssertNotNil(
            wire.range(of: Data([0x14] + zeros + [0xF1, 0x23, 0x45, 0x67, 0x89, 0xAB, 0xCD, 0xEF])))
        XCTAssertNil(wire.range(of: Data([0x13, 0xEC, 0xD1, 0x23, 0x45])), "不是 8 字节的负数")
        XCTAssertNil(wire.range(of: Data([0x13, 0xF1, 0x23, 0x45, 0x67])), "不是 8 字节的负数")

        await receiver.stop()
        await senderSocket.close()
        XCTAssertEqual(network.activeSocketCount, 0)
    }

    // MARK: - 5. 真闭环：CarPlaySameDeviceSource 内置 authSetup + CarPlayMediaHooks(UDP 音频 & 时钟)

    func testClosedLoopAuthSetupUDPAudioTimingAndFeedbackThroughSameDeviceSource() async throws {
        let clock = VirtualClock()
        let fabric = InMemoryFabric()
        let datagramNet = InMemoryDatagramNetwork()
        let receiverDatagrams = datagramNet.host("192.168.43.2")
        let phoneDatagrams = datagramNet.host("192.168.43.1")
        let phoneTimingSocket = try phoneDatagrams.bind(port: 0, options: DatagramOptions())
        let phoneAudioSocket = try phoneDatagrams.bind(port: 0, options: DatagramOptions())

        let iap2Host = ScriptedIAP2Host()
        let signer = FullChainStubSigner()
        let authRecorder = AuthChallengeRecorder()
        let notes = FullChainNotes()

        let env = RuntimeEnv(
            clock: clock, random: DeterministicRandom(), fabric: fabric,
            datagrams: receiverDatagrams, notes: notes)

        let accessory = CarPlayCrypto.generateEd25519()
        let controller = CarPlayCrypto.generateEd25519()
        let controllerID = Data("iphone-closed-loop".utf8)
        let config = CarPlaySameDeviceConfig(
            deviceName: "CastLink-ClosedLoop",
            accessoryLTSK: accessory.privateKey,
            accessoryLTPK: accessory.publicKey,
            knownControllers: [controllerID: controller.publicKey])

        let source = CarPlaySameDeviceSource.liveIAP2(
            identityStore: FullChainIdentityStore(),
            transport: iap2Host,
            signer: signer,
            localAddress: "192.168.43.2",
            clock: clock,
            config: config,
            authSetup: { challenge in
                authRecorder.record(challenge)
                return try signer.sign(challenge: challenge)
            },
            notes: notes)

        let frames = try await source.start(prefer: .hd1080p30, env: env)
        clock.advance(by: .milliseconds(100))
        let requested = await waitUntil { await iap2Host.receivedStartSession() != nil }
        XCTAssertTrue(requested)

        // 直连 CarPlaySameDeviceSource 监听的控制口，跑真实 RTSP：OPTIONS → /auth-setup → pair-verify → SETUP(timing) → SETUP(audio 102) → /feedback。
        // 控制连接从手机的地址（192.168.43.1）来：声音和对时的 UDP 包只收控制连接那一头的地址发来的；
        // 连接报不出对端地址时按「同一台设备」算（本机地址），这里的假手机在另一个地址上，它的包就会被丢掉。
        let control = try await fabric.connect(to: config.controlEndpoint, from: "192.168.43.1")
        let controlInbox = CarPlayTestStreamInbox(control.incoming)
        defer { controlInbox.cancel() }
        var cseq = 0

        // 1. OPTIONS
        cseq += 1
        try await control.send(rtspRequest("OPTIONS", "*", cseq: cseq))
        let optRaw = try await controlInbox.next(description: "OPTIONS 应答")
        let optResp = try parseRTSPResponse(optRaw)
        XCTAssertEqual(optResp.status, 200)

        // 2. POST /auth-setup（走 CarPlaySameDeviceSource 注入的 authSetup 槽位）
        cseq += 1
        let authChallenge = Data([0xAA, 0xBB, 0xCC, 0xDD])
        try await control.send(rtspRequest("POST", "/auth-setup", cseq: cseq, body: authChallenge))
        let authRaw = try await controlInbox.next(description: "/auth-setup 应答")
        let authResp = try parseRTSPResponse(authRaw)
        XCTAssertEqual(authResp.status, 200)
        XCTAssertEqual(authResp.body, Data([0x53, 0x49, 0x47]) + authChallenge)
        XCTAssertEqual(authRecorder.challenges(), [authChallenge])

        // 3. pair-verify M1–M4 → 建立加密控制通道
        let verifyCtrl = CarPlayVerifyController(
            controllerID: controllerID, controllerLTSK: controller.privateKey,
            accessoryLTPK: accessory.publicKey)
        let m1 = TLV8.encode([
            TLV8.Item(type: PairingTLV.Kind.state, value: Data([PairingTLV.State.m1])),
            TLV8.Item(type: PairingTLV.Kind.publicKey, value: verifyCtrl.m1PublicKey),
        ])
        cseq += 1
        try await control.send(
            rtspRequest("POST", "/pair-verify", cseq: cseq, body: m1, type: CarPlayReceiverControl.tlv8Type))
        let m2Raw = try await controlInbox.next(description: "pair-verify M2")
        let m2Resp = try parseRTSPResponse(m2Raw)
        XCTAssertEqual(m2Resp.status, 200)
        let m2Items = try TLV8.decode(m2Resp.body)
        let aPub = try XCTUnwrap(TLV8.firstValue(PairingTLV.Kind.publicKey, in: m2Items))
        let m2Enc = try XCTUnwrap(TLV8.firstValue(PairingTLV.Kind.encryptedData, in: m2Items))
        let m3Enc = try verifyCtrl.finish(accessoryPublicKey: aPub, encrypted: m2Enc)
        let m3 = TLV8.encode([
            TLV8.Item(type: PairingTLV.Kind.state, value: Data([PairingTLV.State.m3])),
            TLV8.Item(type: PairingTLV.Kind.encryptedData, value: m3Enc),
        ])
        cseq += 1
        try await control.send(
            rtspRequest("POST", "/pair-verify", cseq: cseq, body: m3, type: CarPlayReceiverControl.tlv8Type))
        let m4Raw = try await controlInbox.next(description: "pair-verify M4")
        let m4Resp = try parseRTSPResponse(m4Raw)
        XCTAssertEqual(m4Resp.status, 200)

        let secret = try verifyCtrl.sharedSecret(accessoryPublicKey: aPub)
        let cipher = HAPSecureSession(
            sendKey: CarPlayReceiverControl.deriveControlKey(secret, info: "Control-Write-Encryption-Key"),
            recvKey: CarPlayReceiverControl.deriveControlKey(secret, info: "Control-Read-Encryption-Key"))

        // 4. 初始 SETUP（触发 CarPlaySameDeviceMediaHooks.makeTiming 绑定真实 UDP timingPort）
        cseq += 1
        let initSetupBody = try BinaryPlist.serialize(
            .dict(["timingPort": .integer(Int64(phoneTimingSocket.localPort))]))
        let initSetupResp = try await encryptedRTSP(
            control: control, inbox: controlInbox, cipher: cipher,
            request: rtspRequest(
                "SETUP", "rtsp://x/1", cseq: cseq, body: initSetupBody,
                type: CarPlayReceiverControl.plistType))
        XCTAssertEqual(initSetupResp.status, 200)
        guard case .dict(let initDict) = try BinaryPlist.parse(initSetupResp.body),
            case .integer(let timingPort) = initDict["timingPort"]
        else { return XCTFail("初始 SETUP 应返回 timingPort") }
        XCTAssertGreaterThan(timingPort, 0)

        // 5. 音频 SETUP（type 102, 48k 双声道 LPCM，触发 makeAudio 绑定真实 UDP dataPort）
        cseq += 1
        let audioConnID: UInt64 = 505
        let audioSetupBody = try BinaryPlist.serialize(
            .dict([
                "streams": .array([
                    .dict([
                        "type": .integer(102),
                        "audioType": .string("media"),
                        "audioFormat": .integer(32768),
                        "streamConnectionID": .integer(Int64(audioConnID)),
                    ])
                ])
            ]))
        let audioSetupResp = try await encryptedRTSP(
            control: control, inbox: controlInbox, cipher: cipher,
            request: rtspRequest(
                "SETUP", "rtsp://x/1", cseq: cseq, body: audioSetupBody,
                type: CarPlayReceiverControl.plistType))
        XCTAssertEqual(audioSetupResp.status, 200)
        guard case .dict(let audioReplyDict) = try BinaryPlist.parse(audioSetupResp.body),
            case .array(let streamReplies) = audioReplyDict["streams"],
            case .dict(let s0)? = streamReplies.first,
            case .integer(let udpDataPort) = s0["dataPort"]
        else { return XCTFail("音频 SETUP 应返回 UDP dataPort") }
        XCTAssertGreaterThan(udpDataPort, 0)

        // 6. 发送加密 UDP RTP 音频包 → 直接从 CarPlaySameDeviceSource 输出流收到 .audio(AudioFrame)
        let pcmSamples = Data([0x10, 0x20, 0x30, 0x40, 0x50, 0x60, 0x70, 0x80])
        let rtpPacket = try sealDownlinkAudio(
            secret: secret, connectionID: audioConnID, seq: 1, timestamp: 960, nonce: 1,
            payload: pcmSamples)
        try await phoneAudioSocket.send(
            rtpPacket,
            to: DatagramEndpoint(host: "192.168.43.2", port: UInt16(udpDataPort)))

        let mediaInbox = CarPlayTestStreamInbox(frames)
        defer { mediaInbox.cancel() }
        var receivedAudio: AudioFrame?
        while let mediaFrame = try await mediaInbox.nextOrEnd(description: "同机源音频帧") {
            if case .audio(let audio) = mediaFrame {
                receivedAudio = audio
                break
            }
        }
        let audio = try XCTUnwrap(receivedAudio)
        XCTAssertEqual(audio.encoding, .pcm)
        XCTAssertEqual(audio.sampleRate, 48000)
        XCTAssertEqual(audio.channels, 2)
        XCTAssertEqual(audio.payload, Data([0x20, 0x10, 0x40, 0x30, 0x60, 0x50, 0x80, 0x70]))

        // 7. POST /feedback → 返回由 CarPlayMediaTiming + CarPlayUDPAudioReceiver 生成的真实 streams plist
        cseq += 1
        let fbResp = try await encryptedRTSP(
            control: control, inbox: controlInbox, cipher: cipher,
            request: rtspRequest("POST", "/feedback", cseq: cseq))
        XCTAssertEqual(fbResp.status, 200)
        guard case .dict(let fbRoot) = try BinaryPlist.parse(fbResp.body),
            case .array(let fbStreams) = fbRoot["streams"],
            case .dict(let fb0)? = fbStreams.first
        else { return XCTFail("/feedback 应返回 streams 数组") }
        XCTAssertEqual(fb0["type"], .integer(102))
        XCTAssertEqual(fb0["sampleRate"], .integer(48000))
        XCTAssertEqual(fb0["sampleTime"], .integer(960))
        XCTAssertEqual(fb0["streamConnectionID"], .integer(Int64(audioConnID)))

        // 8. 全部停止，确认所有 UDP 套接字归零释放，且关键可观测埋点齐全且不含敏感载荷。
        let recorded = notes.snapshot()
        XCTAssertTrue(recorded.contains { $0.topic == "carplay.iap2.endpoint_published" })
        XCTAssertTrue(recorded.contains { $0.topic == "carplay.iap2.syn_sent" })
        XCTAssertTrue(
            recorded.contains { $0.topic == "carplay.iap2.msg" && $0["dir"] == "in" && $0["id"] == "0xAA00" }
        )
        XCTAssertTrue(
            recorded.contains {
                $0.topic == "carplay.iap2.msg" && $0["dir"] == "out" && $0["id"] == "0x4301"
            })
        XCTAssertTrue(recorded.contains { $0.topic == "carplay.udp_audio.started" && $0["stream"] == "102" })
        XCTAssertTrue(
            recorded.contains { $0.topic == "carplay.udp_audio.first_frame" && $0["stream"] == "102" })

        await control.close()
        await source.stop()
        await phoneTimingSocket.close()
        await phoneAudioSocket.close()
        XCTAssertEqual(datagramNet.activeSocketCount, 0)
    }

    // MARK: - 6. 端到端：控制口 TCP 一接入立刻停 0x4301 3/6/9 s 重发，45 s 超时照旧保留

    func testControlTCPAcceptedStopsStartSessionRetriesWhileKeeping45SecondTimeout() async throws {
        let clock = VirtualClock()
        let fabric = InMemoryFabric()
        let notes = FullChainNotes()
        let iap2Host = ScriptedIAP2Host()
        let env = RuntimeEnv(
            clock: clock, random: DeterministicRandom(), fabric: fabric, notes: notes)

        let config = CarPlaySameDeviceConfig(deviceName: "CastLink-StopRetries")
        let source = CarPlaySameDeviceSource.liveIAP2(
            identityStore: FullChainIdentityStore(),
            transport: iap2Host,
            signer: FullChainStubSigner(),
            localAddress: "192.168.43.2",
            clock: clock,
            config: config,
            notes: notes)

        _ = try await source.start(prefer: .hd1080p30, env: env)
        clock.advance(by: .milliseconds(100))
        let requested = await waitUntil { await iap2Host.startSessionCount() == 1 }
        XCTAssertTrue(requested, "初始 0x4301 应发出 1 次")

        // 只建控制口 TCP 连接，不发任何 RTSP/配对报文：应立即触发 observeControlConnections 停重发。
        let control = try await fabric.connect(to: config.controlEndpoint)
        let stoppedRetries = await waitUntil {
            notes.snapshot().contains { $0.topic == "carplay.iap2.retries_stopped" }
        }
        XCTAssertTrue(stoppedRetries, "控制口 TCP 一接入就应记录 carplay.iap2.retries_stopped")

        // 拨钟 12 秒越过 3/6/9 秒重试窗，确认不会再发出重复的 0x4301。
        clock.advance(by: .seconds(12))
        try? await Task.sleep(nanoseconds: 20_000_000)
        let countAfter12s = await iap2Host.startSessionCount()
        XCTAssertEqual(countAfter12s, 1, "TCP accepted 后 3/6/9 秒不得再重发 0x4301")

        // 拨钟至 46 秒：未完成配对/起流仍应触发 45 秒控制超时，且诊断带上 accepted=1。
        clock.advance(by: .seconds(34))
        let timedOut = await waitUntil {
            notes.snapshot().contains {
                $0.topic == "carplay.iap2.control_connect_timeout" && $0["accepted"] == "1"
            }
        }
        XCTAssertTrue(timedOut, "45 秒超时应保留并在诊断中带 accepted=1")

        await control.close()
        await source.stop()
    }

    // MARK: - 6b. 端到端：控制连接早断 1 秒去抖后恢复重发 0x4301

    /// 钟上此刻挂着几个「还有整 1 秒到期」的定时器。控制连接走了之后上层去挂去抖的那一秒是隔着几个任务的事，
    /// 用例数着它多出来一个再拨钟；只看「有没有」会被别的正好也是 1 秒的定时器（追关键帧）顶替。
    private static func oneSecondTimers(on clock: VirtualClock) -> Int {
        clock.pendingDelays.filter { $0 == .seconds(1) }.count
    }

    func testControlConnectionLeavingBeforeVideoReinvitesAfterDebounceAndPreservesAcceptedTimeout()
        async throws
    {
        let clock = VirtualClock()
        let fabric = InMemoryFabric()
        let notes = FullChainNotes()
        let iap2Host = ScriptedIAP2Host()
        let env = RuntimeEnv(
            clock: clock, random: DeterministicRandom(), fabric: fabric, notes: notes)

        let config = CarPlaySameDeviceConfig(deviceName: "CastLink-Reinvite")
        let source = CarPlaySameDeviceSource.liveIAP2(
            identityStore: FullChainIdentityStore(),
            transport: iap2Host,
            signer: FullChainStubSigner(),
            localAddress: "192.168.43.2",
            clock: clock,
            config: config,
            notes: notes)

        _ = try await source.start(prefer: .hd1080p30, env: env)
        clock.advance(by: .milliseconds(100))
        let requested = await waitUntil { await iap2Host.startSessionCount() == 1 }
        XCTAssertTrue(requested, "初始 0x4301 应发出 1 次")
        let count: @Sendable (String) -> Int = { topic in
            notes.snapshot().filter { $0.topic == topic }.count
        }

        // 1. 手机接入后迅速断开，但在 1 秒去抖窗口内 conn=2 紧跟进来：不得抢发 0x4301。
        let probe = try await fabric.connect(to: config.controlEndpoint)
        let stopped1 = await waitUntil { count("carplay.iap2.retries_stopped") == 1 }
        XCTAssertTrue(stopped1)
        await probe.close()
        let probeEnded = await waitUntil {
            notes.snapshot().contains { $0.topic == "carplay.receiver.control" && $0["event"] == "ended" }
        }
        XCTAssertTrue(probeEnded)
        clock.advance(by: .milliseconds(400))
        let realConn = try await fabric.connect(to: config.controlEndpoint)
        let secondAccepted = await waitUntil {
            notes.snapshot().filter {
                $0.topic == "carplay.receiver.control" && $0["event"] == "accepted"
            }.count == 2
        }
        XCTAssertTrue(secondAccepted)
        clock.advance(by: .seconds(2))
        try? await Task.sleep(nanoseconds: 15_000_000)
        let countAfterFastReconnect = await iap2Host.startSessionCount()
        XCTAssertEqual(countAfterFastReconnect, 1, "1 秒去抖窗口内新连接到达不得触发恢复重发")
        XCTAssertEqual(count("carplay.iap2.retries_resumed"), 0)

        // 2. 真正断开且满 1 秒无新连接 → 立刻补发 0x4301（resume=1）并恢复 3/6/9s 重发。
        let oneSecondTimers = Self.oneSecondTimers(on: clock)
        await realConn.close()
        let secondEnded = await waitUntil {
            notes.snapshot().filter {
                $0.topic == "carplay.receiver.control" && $0["event"] == "ended"
            }.count == 2
        }
        XCTAssertTrue(secondEnded)
        // 「走了」那一笔记下之后，接收端还要收尾、再叫上层、上层再去挂去抖的那一秒——都在别的任务里。
        // 等那个定时器真挂上了再拨钟：拨早了它挂在拨过之后，就再也到不了点（撑开空当连跑时 12 个种子败 2 个）。
        let debounceArmed = await waitUntil { Self.oneSecondTimers(on: clock) > oneSecondTimers }
        XCTAssertTrue(debounceArmed, "控制口上一条都不剩之后应挂上去抖的那一秒")
        clock.advance(by: .seconds(1))
        let reinvited = await waitUntil { await iap2Host.startSessionCount() == 2 }
        XCTAssertTrue(reinvited, "控制口断满 1 秒应立刻补发 0x4301")
        XCTAssertTrue(
            notes.snapshot().contains {
                $0.topic == "carplay.iap2.retries_resumed" && $0["round"] == "1"
            })
        let sawResumedMsg = await waitUntil {
            notes.snapshot().contains {
                $0.topic == "carplay.iap2.msg" && $0["id"] == "0x4301" && $0["resume"] == "1"
            }
        }
        XCTAssertTrue(sawResumedMsg)

        // 恢复后 3 秒定时重发照常生效：确认新挂上 3 秒定时重发后再拨钟。
        let retryArmed = await waitUntil {
            clock.scheduledCount > 0 && clock.pendingDelays.contains(.seconds(3))
        }
        XCTAssertTrue(retryArmed, "恢复后应挂上 3 秒定时重发")
        clock.advance(by: .seconds(3))
        let retried = await waitUntil { await iap2Host.startSessionCount() == 3 }
        XCTAssertTrue(retried, "恢复后 3 秒应按定时重发一次")

        // 3. 即使 45 秒总超时发生时处于断开态，归因仍保留 accepted=1（stalledAfterPhoneConnected）。
        clock.advance(by: .seconds(40))
        let timedOut = await waitUntil {
            notes.snapshot().contains {
                $0.topic == "carplay.iap2.control_connect_timeout" && $0["accepted"] == "1"
            }
        }
        XCTAssertTrue(timedOut, "曾经来连过的会话满 45 秒仍应记 accepted=1")
        let ending = await source.endingBeforeFirstPicture()
        XCTAssertEqual(ending, .stalledAfterPhoneConnected)

        await source.stop()
    }

    func testControlConnectionLeavingWhileAnotherRemainsDoesNotReinvite() async throws {
        let clock = VirtualClock()
        let fabric = InMemoryFabric()
        let notes = FullChainNotes()
        let iap2Host = ScriptedIAP2Host()
        let env = RuntimeEnv(
            clock: clock, random: DeterministicRandom(), fabric: fabric, notes: notes)

        let config = CarPlaySameDeviceConfig(deviceName: "CastLink-MultiControl")
        let source = CarPlaySameDeviceSource.liveIAP2(
            identityStore: FullChainIdentityStore(),
            transport: iap2Host,
            signer: FullChainStubSigner(),
            localAddress: "192.168.43.2",
            clock: clock,
            config: config,
            notes: notes)

        _ = try await source.start(prefer: .hd1080p30, env: env)
        clock.advance(by: .milliseconds(100))
        let requested = await waitUntil { await iap2Host.startSessionCount() == 1 }
        XCTAssertTrue(requested)

        let first = try await fabric.connect(to: config.controlEndpoint)
        let second = try await fabric.connect(to: config.controlEndpoint)
        let bothIn = await waitUntil {
            notes.snapshot().filter {
                $0.topic == "carplay.receiver.control" && $0["event"] == "accepted"
            }.count == 2
        }
        XCTAssertTrue(bothIn)

        await first.close()
        let firstGone = await waitUntil {
            notes.snapshot().contains { $0.topic == "carplay.receiver.control" && $0["event"] == "ended" }
        }
        XCTAssertTrue(firstGone)
        clock.advance(by: .seconds(5))
        try? await Task.sleep(nanoseconds: 15_000_000)
        let countWhileOneRemains = await iap2Host.startSessionCount()
        XCTAssertEqual(countWhileOneRemains, 1, "还有一条控制连接在：不再请")
        XCTAssertFalse(notes.snapshot().contains { $0.topic == "carplay.iap2.retries_resumed" })

        let oneSecondTimers = Self.oneSecondTimers(on: clock)
        await second.close()
        let bothGone = await waitUntil {
            notes.snapshot().filter {
                $0.topic == "carplay.receiver.control" && $0["event"] == "ended"
            }.count == 2
        }
        XCTAssertTrue(bothGone)
        // 同上：等去抖的那一秒真挂上了再拨钟。
        let debounceArmed = await waitUntil { Self.oneSecondTimers(on: clock) > oneSecondTimers }
        XCTAssertTrue(debounceArmed, "最后一条也走了之后应挂上去抖的那一秒")
        clock.advance(by: .seconds(1))
        let reinvited = await waitUntil { await iap2Host.startSessionCount() == 2 }
        XCTAssertTrue(reinvited, "最后一条也断开满 1 秒后应补发 0x4301")

        await source.stop()
    }

    // MARK: - 6c. 端到端：出画后控制口全断 → 1 秒去抖补发 0x4301，回来不断流 / 30 秒不回干净结束

    func testPostVideoControlDropReinvitesAndResumesStreamWhenPhoneReturns() async throws {
        let clock = VirtualClock()
        let fabric = InMemoryFabric()
        let notes = FullChainNotes()
        let iap2Host = ScriptedIAP2Host()
        let env = RuntimeEnv(
            clock: clock, random: DeterministicRandom(), fabric: fabric, notes: notes)

        let accessory = CarPlayCrypto.generateEd25519()
        let controller = CarPlayCrypto.generateEd25519()
        let controllerID = Data("iphone-post-video-return".utf8)
        let config = CarPlaySameDeviceConfig(
            deviceName: "CastLink-PostVideoReturn",
            accessoryLTSK: accessory.privateKey,
            accessoryLTPK: accessory.publicKey,
            knownControllers: [controllerID: controller.publicKey])

        let source = CarPlaySameDeviceSource.liveIAP2(
            identityStore: FullChainIdentityStore(),
            transport: iap2Host,
            signer: FullChainStubSigner(),
            localAddress: "127.0.0.1",
            clock: clock,
            config: config,
            notes: notes)

        let frames = try await source.start(prefer: .hd1080p30, env: env)
        let frameInbox = CarPlayTestStreamInbox(frames)
        defer { frameInbox.cancel() }

        clock.advance(by: .milliseconds(100))
        let sawInitial = await waitUntil { await iap2Host.startSessionCount() == 1 }
        XCTAssertTrue(sawInitial)

        // 第 1 通：完整出首帧后控制口断开。
        let phone1 = StreamingCarPlayPhone(
            controllerID: controllerID, controllerLTSK: controller.privateKey,
            accessoryLTPK: accessory.publicKey, streamConnectionID: 1)
        let idr1 = startCode + Data([0x65, 0x11])
        try await phone1.connect(env: env, host: "carplay-receiver", sps: sps, pps: pps) { _ in }
        try await phone1.send(idr1)
        _ = try await frameInbox.next(description: "第 1 通 IDR")
        let sawConnected = await waitUntil {
            notes.snapshot().contains { $0.topic == "carplay.iap2.control_connected" }
        }
        XCTAssertTrue(sawConnected)

        let oneSecondTimers = Self.oneSecondTimers(on: clock)
        await phone1.close()
        let sawEnded = await waitUntil {
            notes.snapshot().contains { $0.topic == "carplay.receiver.control" && $0["event"] == "ended" }
        }
        XCTAssertTrue(sawEnded)

        // 1 秒去抖后自动补发 0x4301 并恢复定时重发，同时帧流保持打开。
        // 等去抖的那一秒真挂上了再拨钟（见上面那条用例里的说明）。
        let debounceArmed = await waitUntil { Self.oneSecondTimers(on: clock) > oneSecondTimers }
        XCTAssertTrue(debounceArmed, "出画面之后控制口上一条都不剩，应挂上去抖的那一秒")
        let beforeReconnect = clock.scheduledCount
        clock.advance(by: .seconds(1))
        let sawReconnect = await waitUntil { await iap2Host.startSessionCount() == 2 }
        XCTAssertTrue(sawReconnect)
        XCTAssertTrue(
            notes.snapshot().contains {
                $0.topic == "carplay.iap2.reconnect_started" && $0["round"] == "1"
            })
        let retryArmed = await clock.newTimer(since: beforeReconnect, lasting: .seconds(3))
        XCTAssertTrue(retryArmed, "重请 0x4301 发出后应挂上 3 秒重试定时")
        clock.advance(by: .seconds(3))
        let sawRetry = await waitUntil { await iap2Host.startSessionCount() == 3 }
        XCTAssertTrue(sawRetry)

        // 手机在 30 秒时限内重新连回来：画面接着出，且拨钟 60 秒不会触发重连超时。
        let phone2 = StreamingCarPlayPhone(
            controllerID: controllerID, controllerLTSK: controller.privateKey,
            accessoryLTPK: accessory.publicKey, streamConnectionID: 2)
        let idr2 = startCode + Data([0x65, 0x22])
        try await phone2.connect(env: env, host: "carplay-receiver", sps: sps, pps: pps) { _ in }
        try await phone2.send(idr2)
        let resumedIDR = try await frameInbox.next(description: "第 2 通 IDR")
        if case .video(let video) = resumedIDR {
            XCTAssertTrue(video.keyframe)
        } else {
            XCTFail("期望视频关键帧")
        }

        clock.advance(by: .seconds(60))
        try? await Task.sleep(nanoseconds: 15_000_000)
        XCTAssertFalse(
            notes.snapshot().contains { $0.topic == "carplay.iap2.control_reconnect_timeout" })

        await phone2.close()
        await source.stop()
    }

    func testPostVideoControlDropTimesOutCleanlyWhenPhoneDoesNotReturn() async throws {
        let clock = VirtualClock()
        let fabric = InMemoryFabric()
        let notes = FullChainNotes()
        let iap2Host = ScriptedIAP2Host()
        let env = RuntimeEnv(
            clock: clock, random: DeterministicRandom(), fabric: fabric, notes: notes)

        let accessory = CarPlayCrypto.generateEd25519()
        let controller = CarPlayCrypto.generateEd25519()
        let controllerID = Data("iphone-post-video-timeout".utf8)
        let config = CarPlaySameDeviceConfig(
            deviceName: "CastLink-PostVideoTimeout",
            accessoryLTSK: accessory.privateKey,
            accessoryLTPK: accessory.publicKey,
            knownControllers: [controllerID: controller.publicKey])

        let source = CarPlaySameDeviceSource.liveIAP2(
            identityStore: FullChainIdentityStore(),
            transport: iap2Host,
            signer: FullChainStubSigner(),
            localAddress: "127.0.0.1",
            clock: clock,
            config: config,
            notes: notes)

        let frames = try await source.start(prefer: .hd1080p30, env: env)
        let frameInbox = CarPlayTestStreamInbox(frames)
        defer { frameInbox.cancel() }

        clock.advance(by: .milliseconds(100))
        let sawInitial = await waitUntil { await iap2Host.startSessionCount() == 1 }
        XCTAssertTrue(sawInitial)

        let phone = StreamingCarPlayPhone(
            controllerID: controllerID, controllerLTSK: controller.privateKey,
            accessoryLTPK: accessory.publicKey, streamConnectionID: 1)
        try await phone.connect(env: env, host: "carplay-receiver", sps: sps, pps: pps) { _ in }
        try await phone.send(startCode + Data([0x65, 0x33]))
        _ = try await frameInbox.next(description: "首帧 IDR")
        let sawConnected = await waitUntil {
            notes.snapshot().contains { $0.topic == "carplay.iap2.control_connected" }
        }
        XCTAssertTrue(sawConnected)

        // 手机挂断且不再回来：1 秒后发重请，30 秒后干净结束帧流（不再停死在最后一帧）。
        let oneSecondTimers = Self.oneSecondTimers(on: clock)
        await phone.close()
        let sawEnded = await waitUntil {
            notes.snapshot().contains { $0.topic == "carplay.receiver.control" && $0["event"] == "ended" }
        }
        XCTAssertTrue(sawEnded)
        let debounceArmed = await waitUntil { Self.oneSecondTimers(on: clock) > oneSecondTimers }
        XCTAssertTrue(debounceArmed, "出画面之后控制口上一条都不剩，应挂上去抖的那一秒")
        let beforeReconnect = clock.scheduledCount
        clock.advance(by: .seconds(1))
        let sawReconnect = await waitUntil { await iap2Host.startSessionCount() == 2 }
        XCTAssertTrue(sawReconnect)
        let reconnectStepArmed = await clock.newTimer(since: beforeReconnect, lasting: .seconds(1))
        XCTAssertTrue(reconnectStepArmed, "进入重连后应挂上首拍 1 秒步进定时")

        for _ in 0..<29 {
            let rearmed = await clock.advance(by: .seconds(1), thenAwaitTimer: .seconds(1))
            XCTAssertTrue(rearmed)
        }
        clock.advance(by: .seconds(1))
        let streamEnded = try await frameInbox.nextOrEnd(description: "重连超时后帧流应干净结束")
        XCTAssertNil(streamEnded)
        XCTAssertTrue(
            notes.snapshot().contains { $0.topic == "carplay.iap2.control_reconnect_timeout" })
        XCTAssertTrue(
            notes.snapshot().contains {
                $0.topic == "carplay.same_device.activator_ended"
                    && $0["reason"] == "control_reconnect_timeout"
            })
        await source.stop()
    }

    /// 手机未等主动请求就自行连入的场景：口一开手机就进来，配件连接随后
    /// 才握手，`0x4300` 到的时候控制口已经接入，到出画面为止一条 `0x4301` 都没发过。出了画面之后控制口断了，
    /// 照样要请它回来、它回来画面接着出（避免记了「再请」却不发 `0x4301` 导致画面永久卡住）。
    func testAPhoneThatConnectedBeforeBeingInvitedIsInvitedBackAfterAPostVideoDrop() async throws {
        let clock = VirtualClock()
        let fabric = InMemoryFabric()
        let notes = FullChainNotes()
        let iap2Host = ScriptedIAP2Host()
        let env = RuntimeEnv(
            clock: clock, random: DeterministicRandom(), fabric: fabric, notes: notes)

        let accessory = CarPlayCrypto.generateEd25519()
        let controller = CarPlayCrypto.generateEd25519()
        let controllerID = Data("iphone-came-uninvited".utf8)
        let config = CarPlaySameDeviceConfig(
            deviceName: "CastLink-CameUninvited",
            accessoryLTSK: accessory.privateKey,
            accessoryLTPK: accessory.publicKey,
            knownControllers: [controllerID: controller.publicKey])

        let source = CarPlaySameDeviceSource.liveIAP2(
            identityStore: FullChainIdentityStore(),
            transport: iap2Host,
            signer: FullChainStubSigner(),
            localAddress: "127.0.0.1",
            clock: clock,
            config: config,
            notes: notes)

        let frames = try await source.start(prefer: .hd1080p30, env: env)
        let frameInbox = CarPlayTestStreamInbox(frames)
        defer { frameInbox.cancel() }

        // 手机先进来：配件连接的握手还没开始（钟还没拨过发 SYN 的那 100 毫秒）。
        let phone1 = StreamingCarPlayPhone(
            controllerID: controllerID, controllerLTSK: controller.privateKey,
            accessoryLTPK: accessory.publicKey, streamConnectionID: 1)
        try await phone1.connect(env: env, host: "carplay-receiver", sps: sps, pps: pps) { _ in }
        let sawAccepted = await waitUntil {
            notes.snapshot().contains { $0.topic == "carplay.iap2.retries_stopped" }
        }
        XCTAssertTrue(sawAccepted, "控制口接入要先让配件连接那一头知道")
        clock.advance(by: .milliseconds(100))
        let sawAvailable = await waitUntil {
            notes.snapshot().contains { $0.topic == "carplay.iap2.carplay_available" }
        }
        XCTAssertTrue(sawAvailable)
        try await phone1.send(startCode + Data([0x65, 0x11]))
        _ = try await frameInbox.next(description: "第 1 通 IDR")
        let sawConnected = await waitUntil {
            notes.snapshot().contains { $0.topic == "carplay.iap2.control_connected" }
        }
        XCTAssertTrue(sawConnected)
        let invitedSoFar = await iap2Host.startSessionCount()
        XCTAssertEqual(invitedSoFar, 0, "前提：到出画面为止没请过手机")

        let beforeDebounce = clock.scheduledCount
        await phone1.close()
        let debounceArmed = await clock.newTimer(since: beforeDebounce, lasting: .seconds(1))
        XCTAssertTrue(debounceArmed, "出画面之后控制口上一条都不剩，应挂上去抖的那一秒")
        let beforeRecall = clock.scheduledCount
        clock.advance(by: .seconds(1))
        let invited = await waitUntil { await iap2Host.startSessionCount() == 1 }
        XCTAssertTrue(invited, "断了要请它回来：这是这一遍头一条 0x4301")
        XCTAssertTrue(
            notes.snapshot().contains {
                $0.topic == "carplay.iap2.reconnect_started" && $0["round"] == "1"
            })
        let limitRunning = await clock.newTimer(since: beforeRecall, lasting: .seconds(1))
        XCTAssertTrue(limitRunning, "等它回来的时限要走起来")

        let phone2 = StreamingCarPlayPhone(
            controllerID: controllerID, controllerLTSK: controller.privateKey,
            accessoryLTPK: accessory.publicKey, streamConnectionID: 2)
        try await phone2.connect(env: env, host: "carplay-receiver", sps: sps, pps: pps) { _ in }
        try await phone2.send(startCode + Data([0x65, 0x22]))
        let resumed = try await frameInbox.next(description: "第 2 通 IDR")
        if case .video(let video) = resumed {
            XCTAssertTrue(video.keyframe)
        } else {
            XCTFail("期望视频关键帧")
        }

        await phone2.close()
        await source.stop()
    }

    // MARK: - 7. 端到端：onPairing + CarPlayPairingIdentityStore 落盘后二次启动直接 pair-verify

    func testOnPairingForwardsNewlyPairedControllerAndEnablesSubsequentVerifyWithoutRepairing()
        async throws
    {
        let controller = CarPlayCrypto.generateEd25519()
        let controllerID = Data("iphone-run-b-first-pair".utf8)
        let sharedStorage = SharedPairingStorage()
        let notes1 = FullChainNotes()

        // 第 1 次运行：存储为空，CarPlayPairingIdentityStore 首次随机生成设备 MAC/UUID/密钥（绝非写死常量）。
        let store1 = CarPlayPairingIdentityStore(storage: sharedStorage, notes: notes1)
        XCTAssertEqual(store1.origin, .created)
        XCTAssertNotEqual(store1.identity.deviceID, CarPlaySameDeviceConfig.defaultDeviceID)
        XCTAssertNotEqual(store1.identity.pairingID, CarPlaySameDeviceConfig.defaultPairingID)

        let clock1 = VirtualClock()
        let fabric1 = InMemoryFabric()
        let iap2Host1 = ScriptedIAP2Host()
        let env1 = RuntimeEnv(
            clock: clock1, random: DeterministicRandom(), fabric: fabric1, notes: notes1)
        let config1 = store1.configuration(
            from: CarPlaySameDeviceConfig(deviceName: "CastLink-RunB", setupPIN: "3939"))
        let source1 = CarPlaySameDeviceSource.liveIAP2(
            identityStore: FullChainIdentityStore(),
            transport: iap2Host1,
            signer: FullChainStubSigner(),
            localAddress: "192.168.43.2",
            clock: clock1,
            config: config1,
            onPairing: store1.onPairing)

        _ = try await source1.start(prefer: .hd1080p30, env: env1)
        let control1 = try await fabric1.connect(to: config1.controlEndpoint)
        let in1 = CarPlayTestStreamInbox(control1.incoming)
        defer { in1.cancel() }

        let setupCtrl = CarPlaySetupController(
            pin: config1.setupPIN, controllerID: controllerID,
            controllerLTSK: controller.privateKey, controllerLTPK: controller.publicKey)

        // M1 → M2
        let m1 = TLV8.encode([
            TLV8.Item(type: PairingTLV.Kind.state, value: Data([PairingTLV.State.m1])),
            TLV8.Item(type: PairingTLV.Kind.method, value: Data([0])),
        ])
        try await control1.send(rtspRequest("POST", "/pair-setup", cseq: 1, body: m1))
        let m2Raw = try await in1.next(description: "pair-setup M2")
        let m2Resp = try parseRTSPResponse(m2Raw)
        XCTAssertEqual(m2Resp.status, 200)
        let m2Items = try TLV8.decode(m2Resp.body)
        let salt = try XCTUnwrap(TLV8.firstValue(PairingTLV.Kind.salt, in: m2Items))
        let bPub = try XCTUnwrap(TLV8.firstValue(PairingTLV.Kind.publicKey, in: m2Items))

        // M3 → M4
        let m3Data = setupCtrl.respondM2(salt: salt, serverPublic: bPub)
        let m3 = TLV8.encode([
            TLV8.Item(type: PairingTLV.Kind.state, value: Data([PairingTLV.State.m3])),
            TLV8.Item(type: PairingTLV.Kind.publicKey, value: m3Data.clientPublic),
            TLV8.Item(type: PairingTLV.Kind.proof, value: m3Data.clientProof),
        ])
        try await control1.send(rtspRequest("POST", "/pair-setup", cseq: 2, body: m3))
        let m4Raw = try await in1.next(description: "pair-setup M4")
        let m4Resp = try parseRTSPResponse(m4Raw)
        XCTAssertEqual(m4Resp.status, 200)

        // M5 → M6
        let m5Enc = try setupCtrl.makeM5(sessionKey: m3Data.sessionKey)
        let m5 = TLV8.encode([
            TLV8.Item(type: PairingTLV.Kind.state, value: Data([PairingTLV.State.m5])),
            TLV8.Item(type: PairingTLV.Kind.encryptedData, value: m5Enc),
        ])
        try await control1.send(rtspRequest("POST", "/pair-setup", cseq: 3, body: m5))
        let m6Raw = try await in1.next(description: "pair-setup M6")
        let m6Resp = try parseRTSPResponse(m6Raw)
        XCTAssertEqual(m6Resp.status, 200)
        let m6Items = try TLV8.decode(m6Resp.body)
        let m6Enc = try XCTUnwrap(TLV8.firstValue(PairingTLV.Kind.encryptedData, in: m6Items))
        let (gotAccID, gotAccLTPK) = try setupCtrl.verifyM6(
            sessionKey: m3Data.sessionKey, encrypted: m6Enc)
        XCTAssertEqual(gotAccID, config1.accessoryID)
        XCTAssertEqual(gotAccLTPK, store1.identity.publicKey)

        // onPairing 经 store1.onPairing 立即落盘并记录诊断。
        XCTAssertEqual(store1.identity.knownControllers, [controllerID: controller.publicKey])
        XCTAssertTrue(
            notes1.snapshot().contains {
                $0.topic == "carplay.pairing_identity.remembered"
                    && $0["controllers"] == "1" && $0["saved"] == "1"
            })

        await control1.close()
        await source1.stop()

        // 第 2 次运行（模拟 App 重启）：同一块存储新建 store2，自动加载同组 MAC/UUID/密钥与认得的手机，直接 pair-verify 通过。
        let notes2 = FullChainNotes()
        let store2 = CarPlayPairingIdentityStore(storage: sharedStorage, notes: notes2)
        XCTAssertEqual(store2.origin, .loaded)
        XCTAssertEqual(store2.identity.deviceID, store1.identity.deviceID)
        XCTAssertEqual(store2.identity.pairingID, store1.identity.pairingID)
        XCTAssertEqual(store2.identity.publicKey, store1.identity.publicKey)
        XCTAssertEqual(store2.identity.knownControllers, [controllerID: controller.publicKey])

        let clock2 = VirtualClock()
        let fabric2 = InMemoryFabric()
        let iap2Host2 = ScriptedIAP2Host()
        let env2 = RuntimeEnv(
            clock: clock2, random: DeterministicRandom(), fabric: fabric2, notes: notes2)
        let config2 = store2.configuration(from: CarPlaySameDeviceConfig(deviceName: "CastLink-RunB"))
        let source2 = CarPlaySameDeviceSource.liveIAP2(
            identityStore: FullChainIdentityStore(),
            transport: iap2Host2,
            signer: FullChainStubSigner(),
            localAddress: "192.168.43.2",
            clock: clock2,
            config: config2,
            onPairing: store2.onPairing)

        _ = try await source2.start(prefer: .hd1080p30, env: env2)
        let control2 = try await fabric2.connect(to: config2.controlEndpoint)
        let in2 = CarPlayTestStreamInbox(control2.incoming)
        defer { in2.cancel() }

        let verifyCtrl = CarPlayVerifyController(
            controllerID: controllerID, controllerLTSK: controller.privateKey,
            accessoryLTPK: store1.identity.publicKey)
        let pv1 = TLV8.encode([
            TLV8.Item(type: PairingTLV.Kind.state, value: Data([PairingTLV.State.m1])),
            TLV8.Item(type: PairingTLV.Kind.publicKey, value: verifyCtrl.m1PublicKey),
        ])
        try await control2.send(rtspRequest("POST", "/pair-verify", cseq: 1, body: pv1))
        let pv2Raw = try await in2.next(description: "重启后 pair-verify M2")
        let pv2Resp = try parseRTSPResponse(pv2Raw)
        XCTAssertEqual(pv2Resp.status, 200)
        let pv2Items = try TLV8.decode(pv2Resp.body)
        let aPub = try XCTUnwrap(TLV8.firstValue(PairingTLV.Kind.publicKey, in: pv2Items))
        let aEnc = try XCTUnwrap(TLV8.firstValue(PairingTLV.Kind.encryptedData, in: pv2Items))
        let pv3Enc = try verifyCtrl.finish(accessoryPublicKey: aPub, encrypted: aEnc)
        let pv3 = TLV8.encode([
            TLV8.Item(type: PairingTLV.Kind.state, value: Data([PairingTLV.State.m3])),
            TLV8.Item(type: PairingTLV.Kind.encryptedData, value: pv3Enc),
        ])
        try await control2.send(rtspRequest("POST", "/pair-verify", cseq: 2, body: pv3))
        let pv4Raw = try await in2.next(description: "重启后 pair-verify M4")
        let pv4Resp = try parseRTSPResponse(pv4Raw)
        XCTAssertEqual(pv4Resp.status, 200)
        let pv4Items = try TLV8.decode(pv4Resp.body)
        XCTAssertNil(
            TLV8.firstValue(PairingTLV.Kind.error, in: pv4Items),
            "重启后从 CarPlayPairingIdentityStore 加载身份应直接 pair-verify 成功")

        await control2.close()
        await source2.stop()
    }

    // MARK: - Helpers

    private func rtspRequest(
        _ method: String, _ uri: String, cseq: Int, body: Data = Data(), type: String? = nil
    ) -> Data {
        var headers = RTSPHeaders()
        headers.set("CSeq", String(cseq))
        if let type { headers.set("Content-Type", type) }
        return RTSPMessage.encode(
            RTSPMessage.Request(method: method, uri: uri, headers: headers, body: body))
    }

    private func parseRTSPResponse(_ data: Data) throws -> (status: Int, body: Data) {
        guard let headEnd = data.range(of: Data("\r\n\r\n".utf8)) else {
            throw ProtocolError.malformed("响应头不完整")
        }
        let head = String(decoding: data[data.startIndex..<headEnd.lowerBound], as: UTF8.self)
        let lines = head.components(separatedBy: "\r\n")
        let status = Int(lines[0].components(separatedBy: " ")[1]) ?? 0
        var length = 0
        for line in lines.dropFirst() {
            let parts = line.components(separatedBy: ": ")
            if parts.count == 2, parts[0].lowercased() == "content-length" {
                length = Int(parts[1]) ?? 0
            }
        }
        return (status, Data(data[headEnd.upperBound...].prefix(length)))
    }

    private func encryptedRTSP(
        control: any Transport,
        inbox: CarPlayTestStreamInbox<Data>,
        cipher: HAPSecureSession,
        request: Data
    ) async throws -> (status: Int, body: Data) {
        try await control.send(try cipher.encrypt(request))
        var plain = Data()
        while let chunk = try await inbox.nextOrEnd(description: "加密 RTSP 应答") {
            for part in try cipher.pushInbound(chunk) { plain.append(part) }
            if let headEnd = plain.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: plain[plain.startIndex..<headEnd.lowerBound], as: UTF8.self)
                var length = 0
                for line in head.components(separatedBy: "\r\n").dropFirst() {
                    let parts = line.components(separatedBy: ": ")
                    if parts.count == 2, parts[0].lowercased() == "content-length" {
                        length = Int(parts[1]) ?? 0
                    }
                }
                if plain.distance(from: headEnd.upperBound, to: plain.endIndex) >= length {
                    return try parseRTSPResponse(plain)
                }
            }
        }
        throw ProtocolError.closed
    }

    private func sealDownlinkAudio(
        secret: Data, connectionID: UInt64, seq: UInt16, timestamp: UInt32, nonce: UInt64,
        payload: Data
    ) throws -> Data {
        let key = CarPlayCrypto.hkdfSHA512(
            ikm: secret,
            salt: Data("DataStream-Salt\(connectionID)".utf8),
            info: Data("DataStream-Output-Encryption-Key".utf8),
            count: 32)
        let header = Data([
            0x80, 96,
            UInt8((seq >> 8) & 0xFF), UInt8(seq & 0xFF),
            UInt8((timestamp >> 24) & 0xFF), UInt8((timestamp >> 16) & 0xFF),
            UInt8((timestamp >> 8) & 0xFF), UInt8(timestamp & 0xFF),
            0x01, 0x02, 0x03, 0x04,
        ])
        let shortNonce = Data(
            stride(from: 0, through: 56, by: 8).map { UInt8(truncatingIfNeeded: nonce >> $0) })
        let sealed = try CarPlayCrypto.chachaPolySeal(
            key: key, nonce: Data(count: 4) + shortNonce, aad: header.suffix(8), plaintext: payload)
        return header + sealed.ciphertext + sealed.tag + shortNonce
    }

    private func waitUntil(
        attempts: Int = 200, condition: @Sendable () async -> Bool
    ) async -> Bool {
        for _ in 0..<attempts {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return false
    }
}

// MARK: - Test Doubles

private struct FullChainIdentityStore: CarPlayIdentityStore {
    let status: CarPlayIdentityStatus = .imported(Date(timeIntervalSince1970: 1_700_000_000))
    let mountConfig = CarPlayIdentityMountConfig()
}

private struct FullChainStubSigner: CarPlayAuthSigner {
    func certificateChain() throws -> Data { Data([0xCA, 0xFE, 0xBA, 0xBE]) }
    func sign(challenge: Data) throws -> Data { Data([0x53, 0x49, 0x47]) + challenge }
}

private final class AuthChallengeRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [Data] = []

    func record(_ challenge: Data) {
        lock.withLock { seen.append(challenge) }
    }

    func challenges() -> [Data] {
        lock.withLock { seen }
    }
}

private final class SharedPairingStorage: CarPlayPairingIdentityStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var blob: Data?

    func read() throws -> Data? {
        lock.withLock { blob }
    }

    func write(_ record: Data) throws {
        lock.withLock { blob = record }
    }
}

private final class FullChainNotes: DiagnosticNotes, @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [DiagnosticNote] = []

    func record(_ note: DiagnosticNote) {
        lock.withLock { entries.append(note) }
    }

    func snapshot() -> [DiagnosticNote] {
        lock.withLock { entries }
    }
}

private actor ScriptedIAP2Host: IAP2ByteTransport {
    private let rejectAuth: Bool
    private var decoder = IAP2LinkDecoder()
    private var continuation: AsyncStream<Data>.Continuation?
    private var hostSeq: UInt8 = 1
    private var stops = 0
    private var startSessionMessage: IAP2ControlMessage?
    private var startSessionMessagesCount = 0

    init(rejectAuth: Bool = false) {
        self.rejectAuth = rejectAuth
    }

    func start(identifier: String, transportType: UInt8) async throws -> AsyncStream<Data> {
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
                                parameters: [IAP2ControlParam(id: 0, value: Data([1, 2, 3, 4]))]))
                    case IAP2AccessoryMessages.challengeResponse:
                        if rejectAuth {
                            try sendHostMessage(
                                IAP2ControlMessage(id: IAP2AccessoryMessages.authenticationFailed))
                        } else {
                            try sendHostMessage(
                                IAP2ControlMessage(id: IAP2AccessoryMessages.authenticationSucceeded))
                            try sendHostMessage(
                                IAP2ControlMessage(id: IAP2AccessoryMessages.startIdentification))
                        }
                    case IAP2AccessoryMessages.identificationInformation:
                        try sendHostMessage(
                            IAP2ControlMessage(id: IAP2AccessoryMessages.identificationAccepted))
                        try sendHostMessage(IAP2ControlMessage(id: IAP2AccessoryMessages.carPlayAvailable))
                    case IAP2AccessoryMessages.startCarPlaySession:
                        startSessionMessage = msg
                        startSessionMessagesCount += 1
                    default:
                        break
                    }
                }
            }
        }
    }

    func stop() async {
        stops += 1
        continuation?.finish()
        continuation = nil
    }

    func stopCount() -> Int { stops }
    func receivedStartSession() -> IAP2ControlMessage? { startSessionMessage }
    func startSessionCount() -> Int { startSessionMessagesCount }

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
