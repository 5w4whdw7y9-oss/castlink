import BinaryPlist
import CarPlayCrypto
import CarPlayPairing
import CarPlayScreenStream
import CastLinkCore
import CastLinkPorts
import Foundation
import RTSPMessage
import XCTest

@testable import CarPlayLoopback
@testable import CarPlaySameDevice
@testable import Simulation

/// `CarPlayMediaTiming` 与 `CarPlayUDPAudioReceiver` 的 `DatagramFabric` 仿真与故障注入测试。
final class CarPlayUDPAudioAndTimingTests: XCTestCase {
    // MARK: - CarPlayMediaTiming

    func testMediaTimingAnswersPeer210AndComputesOffsetOn211() async throws {
        let network = InMemoryDatagramNetwork()
        let receiverHost = network.host("192.168.43.2")
        let phoneHost = network.host("192.168.43.1")
        let phoneSocket = try phoneHost.bind(port: 0, options: DatagramOptions())
        let clock = VirtualClock()

        let timing = try CarPlayMediaTiming(
            datagrams: receiverHost,
            clock: clock,
            peer: DatagramEndpoint(host: "192.168.43.1", port: phoneSocket.localPort),
            originUnixSeconds: 1_700_000_000)
        await timing.start()

        // 1. 接收端启动立即发 210 探测，模拟手机快 0.250 秒、往返耗时 20 ms 回 211。
        let phoneInbox = CarPlayTestStreamInbox(phoneSocket.incoming)
        defer { phoneInbox.cancel() }
        let probe = try await phoneInbox.next(description: "启动 210 探测")
        XCTAssertEqual(probe.data.count, 32)
        XCTAssertEqual(probe.data[1], 210)
        let t1Data = Data(probe.data.suffix(8))
        let t1 = CarPlayMediaTiming.decodeNTP(t1Data)

        clock.advance(by: .milliseconds(20))
        let t2 = CarPlayMediaTiming.encodeNTP(t1 + 0.010 + 0.250)
        let t3 = CarPlayMediaTiming.encodeNTP(t1 + 0.010 + 0.250)
        var reply211 = Data([0x80, 211, 0, 7, 0, 0, 0, 0])
        reply211.append(t1Data)
        reply211.append(t2)
        reply211.append(t3)
        try await phoneSocket.send(
            reply211, to: DatagramEndpoint(host: "192.168.43.2", port: timing.localPort))

        let synced = await waitUntil {
            abs(await timing.currentOffsetSeconds - 0.250) < 0.02
        }
        XCTAssertTrue(synced, "应采纳 211 应答并修正约 +0.25 s 偏移")

        // 2. 模拟手机发 210 请求，接收端应回 211 并原样回显手机时间戳。
        let phoneStamp = CarPlayMediaTiming.encodeNTP(t1 + 1.0)
        var req210 = Data([0x80, 210, 0, 7])
        req210.append(Data(count: 20))
        req210.append(phoneStamp)
        try await phoneSocket.send(
            req210, to: DatagramEndpoint(host: "192.168.43.2", port: timing.localPort))

        let replyFromReceiver = try await phoneInbox.next(description: "对手机 210 的 211 应答")
        XCTAssertEqual(replyFromReceiver.data.count, 32)
        XCTAssertEqual(replyFromReceiver.data[1], 211)
        XCTAssertEqual(Data(replyFromReceiver.data[8..<16]), phoneStamp)

        await timing.stop()
        await phoneSocket.close()
        XCTAssertEqual(network.activeSocketCount, 0, "停止后 UDP 套接字应全部释放")
    }

    // MARK: - CarPlayUDPAudioReceiver

    func testUDPAudioReceiverDecryptsDecodesFiltersForeignHostAndRejectsReplay() async throws {
        let network = InMemoryDatagramNetwork()
        let receiverHost = network.host("192.168.43.2")
        let phoneHost = network.host("192.168.43.1")
        let strangerHost = network.host("192.168.43.99")

        let phoneSocket = try phoneHost.bind(port: 0, options: DatagramOptions())
        let strangerSocket = try strangerHost.bind(port: 0, options: DatagramOptions())

        let secret = Data(repeating: 0x42, count: 32)
        let connID: UInt64 = 777
        let aac48k = try CarPlayAudioFormat(bits: 0x80_0000)  // AAC-LC 48 kHz 立体声
        XCTAssertEqual(aac48k.codec, .aacLC)
        let notes = UDPNoteRecorder()

        let receiver = try CarPlayUDPAudioReceiver(
            datagrams: receiverHost,
            sharedSecret: secret,
            peerHost: "192.168.43.1",
            streamType: 102,
            audioType: "media",
            connectionID: connID,
            format: aac48k,
            decoderFactory: StubCompressedDecoderFactory(),
            notes: notes)
        XCTAssertTrue(receiver.forwardsToSink)

        let audioFrames = await receiver.start()
        let dest = DatagramEndpoint(host: "192.168.43.2", port: receiver.dataPort)

        // 1. 陌生 IP 发来的合法包应直接忽略，不进统计。
        let strangerPacket = try sealDownlinkAudio(
            secret: secret, connectionID: connID, seq: 1, timestamp: 1024, nonce: 1,
            payload: Data([0x99, 0x88]))
        try await strangerSocket.send(strangerPacket, to: dest)

        // 2. 手机发第 1 包 + 重放同一包 + 迟到时间戳包 + 第 2 包。
        let pkt1 = try sealDownlinkAudio(
            secret: secret, connectionID: connID, seq: 1, timestamp: 4800, nonce: 1,
            payload: Data([0x11, 0x22]))
        let latePkt = try sealDownlinkAudio(
            secret: secret, connectionID: connID, seq: 2, timestamp: 4000, nonce: 2,
            payload: Data([0x33, 0x44]))
        let pkt2 = try sealDownlinkAudio(
            secret: secret, connectionID: connID, seq: 3, timestamp: 5824, nonce: 3,
            payload: Data([0x55, 0x66]))

        try await phoneSocket.send(pkt1, to: dest)
        try await phoneSocket.send(pkt1, to: dest)  // 重放包：应被拒绝
        try await phoneSocket.send(latePkt, to: dest)  // 时间戳倒退：应计入 latePackets
        try await phoneSocket.send(pkt2, to: dest)

        let frameInbox = CarPlayTestStreamInbox(audioFrames)
        defer { frameInbox.cancel() }
        let decoded = [
            try await frameInbox.next(description: "第 1 个解码音频帧"),
            try await frameInbox.next(description: "第 2 个解码音频帧"),
        ]

        XCTAssertEqual(decoded.count, 2)
        XCTAssertEqual(decoded[0].encoding, .pcm)
        XCTAssertEqual(decoded[0].sampleRate, 48000)
        XCTAssertEqual(decoded[0].channels, 2)
        XCTAssertEqual(decoded[0].payload, Data([0x11, 0x22, 0x00, 0x00]))
        XCTAssertEqual(decoded[1].payload, Data([0x55, 0x66, 0x00, 0x00]))

        let stats = await receiver.currentStats()
        XCTAssertEqual(stats.packets, 3)  // pkt1 + latePkt + pkt2（重放和陌生 IP 不计入 packets）
        XCTAssertEqual(stats.latePackets, 1)
        // 陌生 IP（peer_mismatch）+ 重放（decrypt_failed）均计入 rejectedPackets。
        XCTAssertEqual(stats.rejectedPackets, 2)
        XCTAssertEqual(stats.decodedFrames, 2)

        let fb = await receiver.feedback(ntpTimestamp: 0x0102_0304_0506_0708)
        XCTAssertEqual(fb.streamType, 102)
        XCTAssertEqual(fb.sampleRate, 48000)
        XCTAssertEqual(fb.sampleTime, 5824)
        XCTAssertEqual(fb.ntpTimestamp, 0x0102_0304_0506_0708)

        await receiver.stop()
        await receiver.stop()  // 幂等：重复 stop 不得重复记 stopped
        let stoppedNotes = notes.snapshot().filter { $0.topic == "carplay.udp_audio.stopped" }
        XCTAssertEqual(stoppedNotes.count, 1)
        let stopped = try XCTUnwrap(stoppedNotes.first)
        XCTAssertEqual(
            stopped.fields.map(\.name),
            ["stream", "audioType", "forwards", "packets", "late", "rejected", "frames"])
        XCTAssertEqual(stopped["stream"], "102")
        XCTAssertEqual(stopped["packets"], "3")
        XCTAssertEqual(stopped["late"], "1")
        XCTAssertEqual(stopped["rejected"], "2")
        XCTAssertEqual(stopped["frames"], "2")
        await phoneSocket.close()
        await strangerSocket.close()
        XCTAssertEqual(network.activeSocketCount, 0, "data/control UDP 套接字应全部释放")
    }

    func testUDPAudioStoppedReportsFullRejectedCountBeyondCapAndSkipsUnstartedReceiver() async throws {
        let network = InMemoryDatagramNetwork()
        let receiverHost = network.host("192.168.43.2")
        let phoneSocket = try network.host("192.168.43.1").bind(port: 0, options: DatagramOptions())
        let notes = UDPNoteRecorder()
        let secret = Data(repeating: 0x22, count: 32)
        let pcm = try CarPlayAudioFormat(bits: 32768)

        // 1. 未 start 即 stop 不记 carplay.udp_audio.stopped。
        let unstarted = try CarPlayUDPAudioReceiver(
            datagrams: receiverHost, sharedSecret: secret, peerHost: "192.168.43.1",
            streamType: 100, connectionID: 1, format: pcm, notes: notes)
        await unstarted.stop()
        XCTAssertTrue(notes.snapshot().isEmpty)

        // 2. 拒收超过 3 次时：carplay.udp_audio.rejected 仍只记前 3 条，但 stopped 记全量总数 5。
        let receiver = try CarPlayUDPAudioReceiver(
            datagrams: receiverHost, sharedSecret: secret, peerHost: "192.168.43.1",
            streamType: 101, connectionID: 2, format: pcm, notes: notes)
        _ = await receiver.start()
        let dest = DatagramEndpoint(host: "192.168.43.2", port: receiver.dataPort)
        for _ in 0..<5 {
            try await phoneSocket.send(Data(repeating: 0x00, count: 40), to: dest)
        }
        let sawFive = await waitUntil { await receiver.currentStats().rejectedPackets == 5 }
        XCTAssertTrue(sawFive)

        await receiver.stop()
        await phoneSocket.close()
        let rejectedNotes = notes.snapshot().filter { $0.topic == "carplay.udp_audio.rejected" }
        XCTAssertEqual(rejectedNotes.count, 3)
        let stopped = try XCTUnwrap(notes.snapshot().last { $0.topic == "carplay.udp_audio.stopped" })
        XCTAssertEqual(stopped["stream"], "101")
        XCTAssertEqual(stopped["packets"], "0")
        XCTAssertEqual(stopped["late"], "0")
        XCTAssertEqual(stopped["rejected"], "5")
        XCTAssertEqual(stopped["frames"], "0")
        XCTAssertEqual(network.activeSocketCount, 0)
    }

    func testUDPAudioReceiverKeepsTelephonyAndSiriOnPhoneWithoutForwarding() async throws {
        let network = InMemoryDatagramNetwork()
        let receiverHost = network.host("192.168.43.2")
        let phoneHost = network.host("192.168.43.1")
        let phoneSocket = try phoneHost.bind(port: 0, options: DatagramOptions())
        let secret = Data(repeating: 0x77, count: 32)
        let opus16k = try CarPlayAudioFormat(bits: 0x1000_0000)  // Opus 16 kHz 单声道

        // 通话流即使使用默认 PassthroughPCMAudioDecoderFactory 也不应要求解码器、也不转发音频帧。
        let receiver = try CarPlayUDPAudioReceiver(
            datagrams: receiverHost,
            sharedSecret: secret,
            peerHost: "192.168.43.1",
            streamType: 100,
            audioType: "telephony",
            connectionID: 888,
            format: opus16k)
        XCTAssertFalse(receiver.forwardsToSink)

        let stream = await receiver.start()
        let pkt = try sealDownlinkAudio(
            secret: secret, connectionID: 888, seq: 1, timestamp: 320, nonce: 1,
            payload: Data([0xAA, 0xBB]))
        try await phoneSocket.send(
            pkt, to: DatagramEndpoint(host: "192.168.43.2", port: receiver.dataPort))

        let received = await waitUntil { await receiver.currentStats().packets == 1 }
        XCTAssertTrue(received)

        await receiver.stop()
        await phoneSocket.close()
        let streamInbox = CarPlayTestStreamInbox(stream)
        defer { streamInbox.cancel() }
        let forwarded = try await streamInbox.nextOrEnd(description: "通话/Siri 流应无转发帧且干净结束")
        XCTAssertNil(forwarded, "通话/Siri 流应留在 iPhone 本机，不得转发给车机")
        XCTAssertEqual(network.activeSocketCount, 0)
    }

    func testWirePCMDecoderSwapsBigEndianToLittleEndianAndRejectsMisalignedFrames() throws {
        let decoder = CarPlayWirePCMDecoder(sampleRate: 48000, channels: 2)
        // 2 声道 1 帧 = 4 字节：左声道 +0x1234 (BE: 12 34)、右声道 -1 (BE: FF FF)。
        let wire = Data([0x12, 0x34, 0xFF, 0xFF, 0x80, 0x00, 0x7F, 0xFF])
        let little = try decoder.decode(wire)
        XCTAssertEqual(little, Data([0x34, 0x12, 0xFF, 0xFF, 0x00, 0x80, 0xFF, 0x7F]))

        // 空载荷返回空数据。
        XCTAssertTrue(try decoder.decode(Data()).isEmpty)

        // 非整数采样帧（双声道 16-bit 每帧 4 字节，给 6 字节）必须报错。
        XCTAssertThrowsError(try decoder.decode(Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06]))) { error in
            guard case ProtocolError.malformed = error else {
                return XCTFail("期望 ProtocolError.malformed，实际 \(error)")
            }
        }
    }

    func testUDPAudioSanitizesUnknownAudioTypeAndRejectsWithoutFreeTextError() async throws {
        let network = InMemoryDatagramNetwork()
        let receiverHost = network.host("192.168.43.2")
        let phoneSocket = try network.host("192.168.43.1").bind(port: 0, options: DatagramOptions())
        let notes = UDPNoteRecorder()
        let secret = Data(repeating: 0x11, count: 32)
        let pcm = try CarPlayAudioFormat(bits: 32768)

        let receiver = try CarPlayUDPAudioReceiver(
            datagrams: receiverHost,
            sharedSecret: secret,
            peerHost: "192.168.43.1",
            streamType: 102,
            audioType: "arbitrary-peer-secret-value",
            connectionID: 42,
            format: pcm,
            notes: notes)
        XCTAssertEqual(receiver.audioType, "other")

        _ = await receiver.start()
        // 发一个损坏包触发 decrypt_failed 诊断。
        try await phoneSocket.send(
            Data(repeating: 0x00, count: 40),
            to: DatagramEndpoint(host: "192.168.43.2", port: receiver.dataPort))
        let sawReject = await waitUntil {
            notes.snapshot().contains { $0.topic == "carplay.udp_audio.rejected" }
        }
        XCTAssertTrue(sawReject)

        let allNotes = notes.snapshot()
        XCTAssertTrue(
            allNotes.contains { $0.topic == "carplay.udp_audio.started" && $0["audioType"] == "other" })
        XCTAssertTrue(
            allNotes.contains {
                $0.topic == "carplay.udp_audio.rejected" && $0["kind"] == "decrypt_failed"
            })
        XCTAssertFalse(
            allNotes.contains { note in
                note.fields.contains { $0.value.contains("arbitrary-peer-secret-value") }
            })

        await receiver.stop()
        await phoneSocket.close()
        XCTAssertEqual(network.activeSocketCount, 0)
    }

    // MARK: - Helpers

    func testIPv6ControlPeerHostMapsCleanlyToIPv4UDPAndRejectsForeignHostsWithDiagnostic() async throws {
        // 1. 映射规则覆盖 :ffff:a.b.c.d、:ffff:xxxx:yyyy、:1 及其展开形式、纯 IPv6 回退。
        XCTAssertEqual(
            CarPlaySameDeviceMediaHooks.resolveIPv4PeerHost("::ffff:192.168.1.23"), "192.168.1.23")
        XCTAssertEqual(
            CarPlaySameDeviceMediaHooks.resolveIPv4PeerHost("::ffff:c0a8:117"), "192.168.1.23")
        XCTAssertEqual(CarPlaySameDeviceMediaHooks.resolveIPv4PeerHost("::1"), "127.0.0.1")
        XCTAssertEqual(CarPlaySameDeviceMediaHooks.resolveIPv4PeerHost("0:0:0:0:0:0:0:1"), "127.0.0.1")
        XCTAssertEqual(
            CarPlaySameDeviceMediaHooks.resolveIPv4PeerHost("fe80::1c2a%en0", fallback: "192.168.1.23"),
            "192.168.1.23")
        XCTAssertEqual(
            CarPlaySameDeviceMediaHooks.resolveIPv4PeerHost("", fallback: "192.168.1.23"),
            "", "未提供对端地址时不得用本机 IPv4 伪造 peerHost")
        XCTAssertEqual(CarPlaySameDeviceMediaHooks.resolveIPv4PeerHost("192.168.43.1"), "192.168.43.1")

        // 2. 控制口走纯 IPv6（如双栈监听后 iOS 连 fe80:...）：音频与对时口放行本机 IPv4、拒收陌生主机并记诊断。
        let net = InMemoryDatagramNetwork()
        let receiverNet = net.host("192.168.1.23")
        let loopbackSender = try receiverNet.bind(port: 0, options: DatagramOptions())
        let foreignSender = try net.host("192.168.1.99").bind(port: 0, options: DatagramOptions())
        let clock = VirtualClock()
        let notes = UDPNoteRecorder()
        let admission: PeerAdmission = { addr in
            addr == "127.0.0.1" || addr == "192.168.1.23"
        }

        let rawPeerHost = "fe80::1c2a%en0"
        let resolvedHost = CarPlaySameDeviceMediaHooks.resolveIPv4PeerHost(
            rawPeerHost, fallback: "192.168.1.23")
        let peerAdmits = CarPlaySameDeviceMediaHooks.peerFilter(
            rawHost: rawPeerHost, resolvedIPv4: resolvedHost, peerAdmission: admission)
        let secret = Data(repeating: 0x55, count: 32)
        let audioChannel = try CarPlayUDPAudioReceiver(
            datagrams: receiverNet, sharedSecret: secret, peerHost: resolvedHost,
            streamType: 100, audioType: "media", connectionID: 77,
            format: try CarPlayAudioFormat(bits: 32768), peerAdmits: peerAdmits, notes: notes)
        let frames = await audioChannel.start()

        // 陌生主机发的音频包必须被拒并记 kind=peer_mismatch（不含 IP 原文）。
        let foreignPacket = try sealDownlinkAudio(
            secret: secret, connectionID: 77, seq: 1, timestamp: 480, nonce: 1,
            payload: Data([0x12, 0x34, 0x56, 0x78]))
        try await foreignSender.send(
            foreignPacket, to: DatagramEndpoint(host: "192.168.1.23", port: audioChannel.dataPort))
        let sawReject = await waitUntil {
            notes.snapshot().contains {
                $0.topic == "carplay.udp_audio.rejected" && $0["kind"] == "peer_mismatch"
            }
        }
        XCTAssertTrue(sawReject)
        XCTAssertFalse(
            notes.snapshot().flatMap { $0.fields.map(\.value) }.joined(separator: " ").contains(
                "192.168.1.99"))

        // 本机 127.0.0.1 发来的合法加密音频包必须放行并产出 LE PCM。
        let frameInbox = CarPlayTestStreamInbox(frames)
        defer { frameInbox.cancel() }
        let localPacket = try sealDownlinkAudio(
            secret: secret, connectionID: 77, seq: 2, timestamp: 960, nonce: 2,
            payload: Data([0x12, 0x34, 0xFF, 0xFF]))
        try await loopbackSender.send(
            localPacket, to: DatagramEndpoint(host: "127.0.0.1", port: audioChannel.dataPort))
        let got = try await frameInbox.next(description: "本机 127.0.0.1 加密音频帧")
        XCTAssertEqual(got.payload, Data([0x34, 0x12, 0xFF, 0xFF]))

        // 对时通道同样在纯 IPv6 peerHost 下响应本机 127.0.0.1 的 210 请求。
        let timingChannel = try CarPlayMediaTiming(
            datagrams: receiverNet, clock: clock,
            peer: DatagramEndpoint(host: resolvedHost, port: 0), peerAdmits: peerAdmits)
        await timingChannel.start()
        let timingInbox = CarPlayTestStreamInbox(loopbackSender.incoming)
        defer { timingInbox.cancel() }
        let stamp = Data([1, 2, 3, 4, 5, 6, 7, 8])
        try await loopbackSender.send(
            Data([0x80, 210, 0, 7]) + Data(count: 20) + stamp,
            to: DatagramEndpoint(host: "127.0.0.1", port: timingChannel.localPort))
        let reply = try await timingInbox.next(description: "纯 IPv6 对端下对时 211 应答")
        XCTAssertEqual(reply.data.count, 32)
        XCTAssertEqual(reply.data[1], 211)

        await timingChannel.stop()
        await audioChannel.stop()
        await loopbackSender.close()
        await foreignSender.close()
    }

    func testUDPAudioReceiverUnwraps32BitRTPTimestampWithoutBackwardJump() async throws {
        let network = InMemoryDatagramNetwork()
        let receiverNet = network.host("127.0.0.1")
        let phoneNet = network.host("127.0.0.1")
        let secret = Data(repeating: 0x3C, count: 32)
        let format = try CarPlayAudioFormat(bits: 0x0000_0008)  // 44.1 kHz, 16-bit, stereo PCM
        let receiver = try CarPlayUDPAudioReceiver(
            datagrams: receiverNet,
            sharedSecret: secret,
            peerHost: "127.0.0.1",
            streamType: 102,
            audioType: "media",
            connectionID: 42,
            format: format)
        let frames = await receiver.start()
        let inbox = CarPlayTestStreamInbox(frames)
        defer { inbox.cancel() }
        let phone = try phoneNet.bind(port: 0, options: DatagramOptions())
        let endpoint = DatagramEndpoint(host: "127.0.0.1", port: receiver.dataPort)

        // 模拟 RFC 3550 随机初值贴近 UInt32.max 并跨 2^32 → 0 回绕：每包间隔 1024 采样。
        let t0: UInt32 = 0xFFFF_FC00  // 距离回绕正好 1024 采样
        let t1: UInt32 = 0x0000_0000  // 回绕后第一包
        let t2: UInt32 = 0x0000_0400  // 回绕后第二包
        let payload = Data([0x00, 0x01, 0x00, 0x02])

        for (index, ts) in [t0, t1, t2].enumerated() {
            let pkt = try sealDownlinkAudio(
                secret: secret, connectionID: 42, seq: UInt16(index + 1), timestamp: ts,
                nonce: UInt64(index + 1), payload: payload)
            try await phone.send(pkt, to: endpoint)
        }

        let f0 = try await inbox.next(description: "回绕前首包")
        let f1 = try await inbox.next(description: "跨 2^32 回绕后首包")
        let f2 = try await inbox.next(description: "回绕后第二包")

        let expectedStepNanos = Int64(1024) * 1_000_000_000 / Int64(format.sampleRate)
        XCTAssertGreaterThan(f1.ptsNanos, f0.ptsNanos, "RTP 32 位时间戳回绕后 ptsNanos 不得倒退 27 小时")
        XCTAssertGreaterThan(f2.ptsNanos, f1.ptsNanos)
        XCTAssertLessThanOrEqual(abs((f1.ptsNanos - f0.ptsNanos) - expectedStepNanos), 1)
        XCTAssertLessThanOrEqual(abs((f2.ptsNanos - f1.ptsNanos) - expectedStepNanos), 1)

        // Feedback 的 sampleTime 保持 32 位线上 RTP 时间戳语义，便于对端对齐。
        let fb = await receiver.feedback(ntpTimestamp: 1)
        XCTAssertEqual(fb.sampleTime, t2)

        await receiver.stop()
        await phone.close()
    }

    func testUDPAudioReceiverForwardsVoiceAudioOnlyWhenExplicitlyEnabled() async throws {
        let network = InMemoryDatagramNetwork()
        let receiverNet = network.host("127.0.0.1")
        let phoneNet = network.host("127.0.0.1")
        let secret = Data(repeating: 0x51, count: 32)
        let format = try CarPlayAudioFormat(bits: 0x0000_0040)  // 24 kHz mono PCM
        let notes = UDPNoteRecorder()
        let receiver = try CarPlayUDPAudioReceiver(
            datagrams: receiverNet,
            sharedSecret: secret,
            peerHost: "127.0.0.1",
            streamType: 100,
            audioType: "speechRecognition",
            connectionID: 1001,
            format: format,
            forwardsVoiceAudio: true,
            notes: notes)
        XCTAssertTrue(receiver.forwardsToSink)
        let frames = await receiver.start()
        let inbox = CarPlayTestStreamInbox(frames)
        defer { inbox.cancel() }
        let phone = try phoneNet.bind(port: 0, options: DatagramOptions())
        let pkt = try sealDownlinkAudio(
            secret: secret, connectionID: 1001, seq: 1, timestamp: 480, nonce: 1,
            payload: Data([0x12, 0x34, 0xAB, 0xCD]))
        try await phone.send(pkt, to: DatagramEndpoint(host: "127.0.0.1", port: receiver.dataPort))
        let got = try await inbox.next(description: "启用 forwardsVoiceAudio 后应解码下发 speechRecognition 音频")
        XCTAssertEqual(got.payload, Data([0x34, 0x12, 0xCD, 0xAB]))
        XCTAssertEqual(got.sampleRate, 24000)
        XCTAssertEqual(got.channels, 1)
        await receiver.stop()
        await phone.close()
        let started = notes.snapshot().first { $0.topic == "carplay.udp_audio.started" }
        XCTAssertEqual(started?["forwards"], "1")
    }

    func testWirePCMEncoderRoundTripsWithDecoderAndRejectsMisalignedPayloads() throws {
        let format = try CarPlayAudioFormat(bits: 0x0000_0040)  // 24 kHz mono PCM
        let encoder = try PassthroughPCMAudioEncoderFactory().makeEncoder(format: format)
        let decoder = try PassthroughPCMAudioDecoderFactory().makeDecoder(format: format)
        let pcmLE = Data([0x34, 0x12, 0xFF, 0x7F, 0x00, 0x80])
        let packets = try encoder.encode(pcmLE)
        XCTAssertEqual(packets, [Data([0x12, 0x34, 0x7F, 0xFF, 0x80, 0x00])])
        XCTAssertEqual(try decoder.decode(packets[0]), pcmLE)
        XCTAssertEqual(try encoder.encode(Data()), [])
        XCTAssertThrowsError(try encoder.encode(Data([0x01, 0x02, 0x03])))
        XCTAssertThrowsError(
            try PassthroughPCMAudioEncoderFactory().makeEncoder(
                format: try CarPlayAudioFormat(bits: 0x2000_0000)))
    }

    func testUDPAudioReceiverSendsEncryptedMicrophoneUplinkPacketsAndPhoneDecryptsExactPCM() async throws {
        let network = InMemoryDatagramNetwork()
        let receiverHost = network.host("192.168.43.2")
        let phoneHost = network.host("192.168.43.1")
        let phoneMicSocket = try phoneHost.bind(port: 0, options: DatagramOptions())
        let phoneInbox = CarPlayTestStreamInbox(phoneMicSocket.incoming)
        let notes = UDPNoteRecorder()

        let secret = Data(repeating: 0x5A, count: 32)
        let connectionID: UInt64 = 0x1122_3344_5566_7788
        let format = try CarPlayAudioFormat(bits: 0x0000_0040)  // 24 kHz mono PCM
        let encoder = try PassthroughPCMAudioEncoderFactory().makeEncoder(format: format)
        let receiver = try CarPlayUDPAudioReceiver(
            datagrams: receiverHost,
            sharedSecret: secret,
            peerHost: "192.168.43.1",
            streamType: 100,
            audioType: "speechRecognition",
            connectionID: connectionID,
            format: format,
            forwardsVoiceAudio: true,
            microphoneUplink: CarPlayUDPAudioReceiver.MicrophoneUplink(
                peerPort: phoneMicSocket.localPort, format: format, encoder: encoder),
            notes: notes)

        let chunk1 = Data((0..<960).map { UInt8(($0 &* 7) & 0xFF) })  // 20 ms @ 24 kHz mono
        let chunk2 = Data((0..<960).map { UInt8(($0 &* 13 &+ 5) & 0xFF) })
        // start 之前即可发（口在构造时已绑好，对齐 CarPlayAudioChannel.sendMicrophone 契约）。
        await receiver.sendMicrophone(chunk1)
        _ = await receiver.start()
        await receiver.sendMicrophone(chunk2)

        let dgram1 = try await phoneInbox.next(description: "麦克风第 1 包")
        let dgram2 = try await phoneInbox.next(description: "麦克风第 2 包")
        let inlet = PhoneMicrophoneInlet(sharedSecret: secret, connectionID: connectionID)
        let p1 = try inlet.open(dgram1.data)
        let p2 = try inlet.open(dgram2.data)
        XCTAssertEqual(p1.payloadType, 100)
        XCTAssertEqual(p1.sequence, 0)
        XCTAssertEqual(p1.timestamp, 0)
        XCTAssertEqual(p1.counter, 0)
        XCTAssertEqual(p1.littleEndianPCM, chunk1)
        XCTAssertEqual(p2.payloadType, 100)
        XCTAssertEqual(p2.sequence, 1)
        XCTAssertEqual(p2.timestamp, 480)
        XCTAssertEqual(p2.counter, 1)
        XCTAssertEqual(p2.littleEndianPCM, chunk2)

        await receiver.stop()
        // stop 之后不再发包。
        await receiver.sendMicrophone(chunk1)
        try? await Task.sleep(nanoseconds: 40_000_000)

        let stats = await receiver.currentStats()
        XCTAssertEqual(stats.uplinkPackets, 2)
        XCTAssertEqual(stats.uplinkErrors, 0)
        let started = notes.snapshot().first { $0.topic == "carplay.udp_audio.started" }
        XCTAssertEqual(started?["micUplink"], "1")
        let first = notes.snapshot().first { $0.topic == "carplay.udp_audio.mic_first_packet" }
        XCTAssertEqual(first?["rate"], "24000")
        let stopped = notes.snapshot().first { $0.topic == "carplay.udp_audio.stopped" }
        XCTAssertEqual(stopped?["micPackets"], "2")
        XCTAssertEqual(stopped?["micErrors"], "0")
        await phoneMicSocket.close()
    }

    /// Opus 编码器偶发先返 0 包、下一次连续吐出 2 包时，每包 RTP 时间戳步进仍恒为 sampleRate/50（不折半）。
    func testUDPAudioReceiverOpusBurstOutputAdvancesTimestampByFull20msPerPacket() async throws {
        let network = InMemoryDatagramNetwork()
        let receiverHost = network.host("192.168.43.2")
        let phoneHost = network.host("192.168.43.1")
        let phoneMicSocket = try phoneHost.bind(port: 0, options: DatagramOptions())
        let phoneInbox = CarPlayTestStreamInbox(phoneMicSocket.incoming)

        let secret = Data(repeating: 0x6B, count: 32)
        let connectionID: UInt64 = 0x2233_4455
        let format = try CarPlayAudioFormat(bits: 0x2000_0000)  // 24 kHz mono Opus
        let encoder = BurstOpusStubEncoder()
        let receiver = try CarPlayUDPAudioReceiver(
            datagrams: receiverHost,
            sharedSecret: secret,
            peerHost: "192.168.43.1",
            streamType: 100,
            audioType: "speechRecognition",
            connectionID: connectionID,
            format: format,
            decoderFactory: StubCompressedDecoderFactory(),
            forwardsVoiceAudio: true,
            microphoneUplink: CarPlayUDPAudioReceiver.MicrophoneUplink(
                peerPort: phoneMicSocket.localPort, format: format, encoder: encoder))

        let chunk = Data(repeating: 0x11, count: 960)  // 20 ms @ 24 kHz mono
        await receiver.sendMicrophone(chunk)  // 第 1 次攒包返 []
        await receiver.sendMicrophone(chunk)  // 第 2 次一次吐出 2 包

        let d1 = try await phoneInbox.next(description: "Opus 突吐第 1 包")
        let d2 = try await phoneInbox.next(description: "Opus 突吐第 2 包")
        let inlet = PhoneMicrophoneInlet(sharedSecret: secret, connectionID: connectionID)
        let p1 = try inlet.open(d1.data)
        let p2 = try inlet.open(d2.data)
        XCTAssertEqual(p1.timestamp, 0)
        XCTAssertEqual(p2.timestamp, 480, "24 kHz Opus 每 20 ms 包时间戳步进应恒为 480，而非均摊折半为 240")
        await receiver.stop()
        await phoneMicSocket.close()
    }

    func testMediaHooksMicrophoneGatingAndGracefulFallbackWhenEncoderMissing() async throws {
        let network = InMemoryDatagramNetwork()
        let receiverHost = network.host("192.168.43.2")
        let phoneHost = network.host("192.168.43.1")
        let phoneMicSocket = try phoneHost.bind(port: 0, options: DatagramOptions())
        let phoneInbox = CarPlayTestStreamInbox(phoneMicSocket.incoming)
        let clock = VirtualClock()
        let notes = UDPNoteRecorder()
        let secret = Data(repeating: 0x3C, count: 32)
        let fields: BinaryPlist.Value = .dict([
            "type": .integer(100),
            "audioType": .string("speechRecognition"),
            "input": .bool(true),
            "dataPort": .integer(Int64(phoneMicSocket.localPort)),
        ])

        // 1. 默认关：enablesMicrophoneUplink=false 时 channel.microphone == nil。
        let disabledHooks = CarPlaySameDeviceMediaHooks.make(
            datagrams: receiverHost, clock: clock, enablesMicrophoneUplink: false, notes: notes)
        let disabledReq = CarPlayMediaHooks.AudioRequest(
            call: 1, sharedSecret: secret, peerHost: "192.168.43.1", streamType: 100,
            audioType: "speechRecognition", connectionID: 10, formatBits: 0x0000_0040, fields: fields)
        let disabledChannel = try XCTUnwrap(try disabledHooks.makeAudio?(disabledReq))
        XCTAssertNil(disabledChannel.microphone)
        await disabledChannel.stop()

        // 2. 打开 + PCM：channel.microphone 就绪，发包可被手机解密。
        let enabledHooks = CarPlaySameDeviceMediaHooks.make(
            datagrams: receiverHost, clock: clock, enablesMicrophoneUplink: true, notes: notes)
        let enabledChannel = try XCTUnwrap(try enabledHooks.makeAudio?(disabledReq))
        XCTAssertEqual(enabledChannel.microphone, CarPlayMicrophoneFormat(sampleRate: 24000, opus: false))
        let chunk = Data(repeating: 0x21, count: 960)
        await enabledChannel.sendMicrophone(chunk)
        let received = try await phoneInbox.next(description: "PCM 麦克风上行包")
        let decrypted = try PhoneMicrophoneInlet(sharedSecret: secret, connectionID: 10).open(received.data)
        XCTAssertEqual(decrypted.littleEndianPCM, chunk)
        await enabledChannel.stop()

        // 3. 打开 + 手机要 Opus 但无 Opus 编码器：不抛错（下行仍可建），microphone 为 nil 并记诊断。
        let opusReq = CarPlayMediaHooks.AudioRequest(
            call: 1, sharedSecret: secret, peerHost: "192.168.43.1", streamType: 100,
            audioType: "speechRecognition", connectionID: 11, formatBits: 0x2000_0000, fields: fields)
        let opusChannel = try XCTUnwrap(try enabledHooks.makeAudio?(opusReq))
        XCTAssertNil(opusChannel.microphone)
        let unavailable = notes.snapshot().first {
            $0.topic == "carplay.udp_audio.mic_encoder_unavailable"
        }
        XCTAssertEqual(unavailable?["codec"], "opus")
        XCTAssertEqual(unavailable?["rate"], "24000")
        await opusChannel.stop()
        await phoneMicSocket.close()
    }

    /// 实验开关 `siriCarMic` 对应的 `forwardsSiriAudio` / `enablesSiriMicrophoneUplink`：
    /// 只放行 Siri 语音识别流（`speechRecognition`）的上行与下行，通话流（`telephony`）保持原样不转发、不上行；
    /// 且 `applyAudioSwitches(leavesAudioToThePhone: true)` 会将四项语音与车麦开关全部关掉。
    func testSiriCarMicConfigOnlyForwardsAndUplinksSpeechRecognitionLeavingTelephonyAlone() async throws {
        var config = CarPlaySameDeviceConfig(
            forwardsVoiceAudio: false, forwardsSiriAudio: true,
            enablesMicrophoneUplink: false, enablesSiriMicrophoneUplink: true)
        XCTAssertTrue(config.forwardsSiriAudio)
        XCTAssertTrue(config.enablesSiriMicrophoneUplink)
        XCTAssertTrue(config.applyAudioSwitches(leavesAudioToThePhone: true))
        XCTAssertFalse(config.declaresAudio)
        XCTAssertFalse(config.forwardsSiriAudio)
        XCTAssertFalse(config.enablesSiriMicrophoneUplink)

        let network = InMemoryDatagramNetwork()
        let receiverHost = network.host("192.168.43.2")
        let phoneHost = network.host("192.168.43.1")
        let phoneMicSocket = try phoneHost.bind(port: 0, options: DatagramOptions())
        let clock = VirtualClock()
        let notes = UDPNoteRecorder()
        let secret = Data(repeating: 0x4D, count: 32)
        let format = try CarPlayAudioFormat(bits: 0x0000_0040)  // PCM 24k mono

        // 下行：只开 forwardsSiriAudio 时，speechRecognition 转发、telephony 不转发。
        let siriDown = try CarPlayUDPAudioReceiver(
            datagrams: receiverHost, sharedSecret: secret, peerHost: "192.168.43.1",
            streamType: 100, audioType: "speechRecognition", connectionID: 20, format: format,
            forwardsVoiceAudio: false, forwardsSiriAudio: true, notes: notes)
        let callDown = try CarPlayUDPAudioReceiver(
            datagrams: receiverHost, sharedSecret: secret, peerHost: "192.168.43.1",
            streamType: 100, audioType: "telephony", connectionID: 21, format: format,
            forwardsVoiceAudio: false, forwardsSiriAudio: true, notes: notes)
        XCTAssertTrue(siriDown.forwardsToSink, "Siri 下行应转发给车机")
        XCTAssertFalse(callDown.forwardsToSink, "电话下行应保持原样不转发")
        await siriDown.stop()
        await callDown.stop()

        // 上行：只开 enablesSiriMicrophoneUplink 时，speechRecognition 建上行、telephony 不建上行。
        let siriOnlyHooks = CarPlaySameDeviceMediaHooks.make(
            datagrams: receiverHost, clock: clock,
            forwardsVoiceAudio: false, forwardsSiriAudio: true,
            enablesMicrophoneUplink: false, enablesSiriMicrophoneUplink: true, notes: notes)
        let siriFields: BinaryPlist.Value = .dict([
            "type": .integer(100), "audioType": .string("speechRecognition"),
            "input": .bool(true), "dataPort": .integer(Int64(phoneMicSocket.localPort)),
        ])
        let callFields: BinaryPlist.Value = .dict([
            "type": .integer(100), "audioType": .string("telephony"),
            "input": .bool(true), "dataPort": .integer(Int64(phoneMicSocket.localPort)),
        ])
        let siriChannel = try XCTUnwrap(
            try siriOnlyHooks.makeAudio?(
                .init(
                    call: 1, sharedSecret: secret, peerHost: "192.168.43.1", streamType: 100,
                    audioType: "speechRecognition", connectionID: 22, formatBits: 0x0000_0040,
                    fields: siriFields)))
        let callChannel = try XCTUnwrap(
            try siriOnlyHooks.makeAudio?(
                .init(
                    call: 1, sharedSecret: secret, peerHost: "192.168.43.1", streamType: 100,
                    audioType: "telephony", connectionID: 23, formatBits: 0x0000_0040,
                    fields: callFields)))
        XCTAssertEqual(siriChannel.microphone, CarPlayMicrophoneFormat(sampleRate: 24000, opus: false))
        XCTAssertNil(callChannel.microphone, "电话流不得拉起车机麦克风上行")
        await siriChannel.stop()
        await callChannel.stop()
        await phoneMicSocket.close()
    }

    func testCarPlaySameDeviceSourceEndToEndMicrophoneRequestsAndUDPUplinkDelivery() async throws {
        let clock = VirtualClock()
        let fabric = InMemoryFabric()
        let datagramNet = InMemoryDatagramNetwork()
        let receiverDatagrams = datagramNet.host("192.168.43.2")
        let phoneDatagrams = datagramNet.host("192.168.43.1")
        let phoneMicSocket = try phoneDatagrams.bind(port: 0, options: DatagramOptions())
        let phoneMicInbox = CarPlayTestStreamInbox(phoneMicSocket.incoming)
        let notes = UDPNoteRecorder()

        let accessory = CarPlayCrypto.generateEd25519()
        let controller = CarPlayCrypto.generateEd25519()
        let controllerID = Data("iphone-mic-e2e".utf8)
        let config = CarPlaySameDeviceConfig(
            deviceName: "CastLink-MicE2E",
            advertisesAirPlayService: false,
            forwardsVoiceAudio: true,
            enablesMicrophoneUplink: true,
            accessoryLTSK: accessory.privateKey,
            accessoryLTPK: accessory.publicKey,
            knownControllers: [controllerID: controller.publicKey])

        let source = CarPlaySameDeviceSource(
            identityStore: StaticImportedIdentityStore(),
            activator: NoopSameDeviceActivator(),
            config: config,
            localIPv4Fallback: "192.168.43.1")
        let env = RuntimeEnv(
            clock: clock, random: DeterministicRandom(), fabric: fabric,
            datagrams: receiverDatagrams, notes: notes)
        _ = try await source.start(prefer: .hd1080p30, env: env)

        let reqStream = source.microphoneRequests()
        let reqInbox = CarPlayTestStreamInbox(reqStream)
        let initialReq = try await reqInbox.next(description: "麦克风初始状态应为 nil")
        XCTAssertNil(initialReq, "手机尚未 SETUP 麦克风前初始状态应为 nil")

        // 模拟手机经 `VirtualCarPlayPhone.open` 完成 pair-verify + Phase 1/2 SETUP，再请求流 100 麦克风。
        let phoneEnv = RuntimeEnv(
            clock: clock, random: DeterministicRandom(), fabric: fabric.host("192.168.43.1"),
            datagrams: phoneDatagrams)
        var opened = try await VirtualCarPlayPhone.open(
            env: phoneEnv, controlEndpoint: config.controlEndpoint, host: "carplay-receiver",
            controllerID: controllerID, controllerLTSK: controller.privateKey,
            accessoryLTPK: accessory.publicKey, streamConnectionID: 1, wantsAudio: false,
            answersCommands: true, onCommand: { _ in })
        let streamConnectionID: UInt64 = 0xCAFE_BABE_0001
        let receiverAudioPort = try await opened.askForMicrophone(
            host: "carplay-receiver", audioType: "speechRecognition", sampleRate: 24000,
            connectionID: streamConnectionID, phonePort: Int(phoneMicSocket.localPort))
        XCTAssertNotNil(receiverAudioPort, "接收端应应答流 100 的 UDP 音频口")

        let asked = try await reqInbox.next(description: "手机 SETUP 流 100 后应发出 24 kHz 麦克风请求")
        XCTAssertEqual(asked, MicrophoneRequest(sampleRate: 24000))

        // 上层交 2 块 20 ms PCM → 经 CarPlaySameDeviceSource → CarPlayLoopbackSource → UDPAudioChannelAdapter → UDP 发往手机。
        let chunkA = Data((0..<960).map { UInt8(($0 &+ 11) & 0xFF) })
        let chunkB = Data((0..<960).map { UInt8(($0 &* 3 &+ 7) & 0xFF) })
        source.deliverMicrophoneAudio(MicrophoneAudio(sampleRate: 24000, pcm: chunkA))
        source.deliverMicrophoneAudio(MicrophoneAudio(sampleRate: 24000, pcm: chunkB))

        let pktA = try await phoneMicInbox.next(description: "端到端麦克风第 1 包")
        let pktB = try await phoneMicInbox.next(description: "端到端麦克风第 2 包")
        let inlet = PhoneMicrophoneInlet(sharedSecret: opened.secret, connectionID: streamConnectionID)
        let openedA = try inlet.open(pktA.data)
        let openedB = try inlet.open(pktB.data)
        XCTAssertEqual(openedA.sequence, 0)
        XCTAssertEqual(openedA.timestamp, 0)
        XCTAssertEqual(openedA.littleEndianPCM, chunkA)
        XCTAssertEqual(openedB.sequence, 1)
        XCTAssertEqual(openedB.timestamp, 480)
        XCTAssertEqual(openedB.littleEndianPCM, chunkB)

        // 停止内容源应立刻通知订阅者释放麦克风（nil）。
        await source.stop()
        let released = try await reqInbox.next(description: "停投后应通知释放麦克风")
        XCTAssertNil(released)
        opened.eventTask?.cancel()
        await opened.event?.close()
        await opened.control.close()
        await phoneMicSocket.close()
    }

    /// 仅开实验开关 `siriCarMic`（不开 `-CastLinkCarMicUplink` / `-CastLinkForwardVoiceAudio` 两个全局调试开关）：
    /// `CarPlaySameDeviceSource` 端到端应记 `siriCarMic=1`、发出 Siri 麦克风请求并将车机 PCM 送达手机。
    func testCarPlaySameDeviceSourceSiriCarMicOnlyUplinksEndToEndWithoutDebugFlags() async throws {
        let clock = VirtualClock()
        let fabric = InMemoryFabric()
        let datagramNet = InMemoryDatagramNetwork()
        let receiverDatagrams = datagramNet.host("192.168.43.2")
        let phoneDatagrams = datagramNet.host("192.168.43.1")
        let phoneMicSocket = try phoneDatagrams.bind(port: 0, options: DatagramOptions())
        let phoneMicInbox = CarPlayTestStreamInbox(phoneMicSocket.incoming)
        let notes = UDPNoteRecorder()

        let accessory = CarPlayCrypto.generateEd25519()
        let controller = CarPlayCrypto.generateEd25519()
        let controllerID = Data("iphone-siri-e2e".utf8)
        let config = CarPlaySameDeviceConfig(
            deviceName: "CastLink-SiriMicE2E",
            advertisesAirPlayService: false,
            forwardsVoiceAudio: false,
            forwardsSiriAudio: true,
            enablesMicrophoneUplink: false,
            enablesSiriMicrophoneUplink: true,
            accessoryLTSK: accessory.privateKey,
            accessoryLTPK: accessory.publicKey,
            knownControllers: [controllerID: controller.publicKey])

        let source = CarPlaySameDeviceSource(
            identityStore: StaticImportedIdentityStore(),
            activator: NoopSameDeviceActivator(),
            config: config,
            localIPv4Fallback: "192.168.43.1")
        let env = RuntimeEnv(
            clock: clock, random: DeterministicRandom(), fabric: fabric,
            datagrams: receiverDatagrams, notes: notes)
        _ = try await source.start(prefer: .hd1080p30, env: env)

        let started = notes.snapshot().first { $0.topic == "carplay.same_device.started" }
        XCTAssertEqual(started?["siriCarMic"], "1", "仅开 siriCarMic 时应记 siriCarMic=1")

        let reqInbox = CarPlayTestStreamInbox(source.microphoneRequests())
        let initialReq = try await reqInbox.next(description: "麦克风初始状态应为 nil")
        XCTAssertNil(initialReq)

        let phoneEnv = RuntimeEnv(
            clock: clock, random: DeterministicRandom(), fabric: fabric.host("192.168.43.1"),
            datagrams: phoneDatagrams)
        var opened = try await VirtualCarPlayPhone.open(
            env: phoneEnv, controlEndpoint: config.controlEndpoint, host: "carplay-receiver",
            controllerID: controllerID, controllerLTSK: controller.privateKey,
            accessoryLTPK: accessory.publicKey, streamConnectionID: 1, wantsAudio: false,
            answersCommands: true, onCommand: { _ in })
        let streamConnectionID: UInt64 = 0xCAFE_BABE_0002
        let receiverAudioPort = try await opened.askForMicrophone(
            host: "carplay-receiver", audioType: "speechRecognition", sampleRate: 24000,
            connectionID: streamConnectionID, phonePort: Int(phoneMicSocket.localPort))
        XCTAssertNotNil(receiverAudioPort)

        let asked = try await reqInbox.next(description: "仅开 siriCarMic 时 Siri SETUP 应发出 24 kHz 请求")
        XCTAssertEqual(asked, MicrophoneRequest(sampleRate: 24000))

        let chunk = Data((0..<960).map { UInt8(($0 &* 5 &+ 3) & 0xFF) })
        source.deliverMicrophoneAudio(MicrophoneAudio(sampleRate: 24000, pcm: chunk))
        let pkt = try await phoneMicInbox.next(description: "Siri 端到端麦克风上行包")
        let openedPkt = try PhoneMicrophoneInlet(
            sharedSecret: opened.secret, connectionID: streamConnectionID
        )
        .open(pkt.data)
        XCTAssertEqual(openedPkt.littleEndianPCM, chunk)

        await source.stop()
        let released = try await reqInbox.next(description: "停投后应通知释放麦克风")
        XCTAssertNil(released)
        opened.eventTask?.cancel()
        await opened.event?.close()
        await opened.control.close()
        await phoneMicSocket.close()
    }

    func testCarPlaySameDeviceSourceDisablesMicrophoneUplinkByDefault() async {
        let source = CarPlaySameDeviceSource(
            identityStore: StaticImportedIdentityStore(),
            activator: NoopSameDeviceActivator(),
            config: CarPlaySameDeviceConfig())
        var received: [MicrophoneRequest?] = []
        for await req in source.microphoneRequests() {
            received.append(req)
        }
        XCTAssertEqual(received, [nil])
    }

    func testAlertAudioTypeRoutesToAlternateLaneAndLogsOnce() {
        // 流 100 的 alert（系统提醒音）归入 .alternate（车机 .tts 独立混音轨），不与 .mainHigh 音乐抢轨。
        XCTAssertEqual(CarPlayLoopbackSource.lane(forStreamType: 100, audioType: "alert"), .alternate)
        XCTAssertEqual(CarPlayLoopbackSource.lane(forStreamType: 100, audioType: "Alert"), .alternate)
        XCTAssertEqual(
            CarPlayLoopbackSource.lane(forStreamType: 100, audioType: "speechRecognition"), .alternate)
        XCTAssertEqual(CarPlayLoopbackSource.lane(forStreamType: 100, audioType: "telephony"), .alternate)
        XCTAssertEqual(CarPlayLoopbackSource.lane(forStreamType: 100, audioType: "media"), .main)
        XCTAssertEqual(CarPlayLoopbackSource.lane(forStreamType: 100, audioType: ""), .main)
        XCTAssertEqual(CarPlayLoopbackSource.lane(forStreamType: 101, audioType: "alert"), .alternate)
        XCTAssertEqual(CarPlayLoopbackSource.lane(forStreamType: 102, audioType: "media"), .mainHigh)

        // 头一次见到 alert 时记一笔 carplay.receiver.audio_alert，重复调用不刷屏。
        let notes = UDPNoteRecorder()
        let journal = ControlJournal(notes: notes, connection: 1)
        journal.noteAlertAudioIfFirst(streamType: 100, lane: .alternate)
        journal.noteAlertAudioIfFirst(streamType: 100, lane: .alternate)
        let alerts = notes.snapshot().filter { $0.topic == "carplay.receiver.audio_alert" }
        XCTAssertEqual(alerts.count, 1)
        XCTAssertEqual(alerts.first?["stream"], "100")
        XCTAssertEqual(alerts.first?["lane"], "alternate")
    }

    func testUDPAudioReceiverStopDrainsReadTaskBeforeRecordingStoppedNote() async throws {
        let network = InMemoryDatagramNetwork()
        let receiverHost = network.host("192.168.43.2")
        let phoneHost = network.host("192.168.43.1")
        let phoneSocket = try phoneHost.bind(port: 0, options: DatagramOptions())
        let notes = UDPNoteRecorder()
        let secret = Data(repeating: 0x33, count: 32)
        let format = try CarPlayAudioFormat(bits: 32768)  // 48 kHz stereo PCM
        let receiver = try CarPlayUDPAudioReceiver(
            datagrams: receiverHost,
            sharedSecret: secret,
            peerHost: "192.168.43.1",
            streamType: 100,
            audioType: "alert",
            connectionID: 77,
            format: format,
            notes: notes)

        let stream = await receiver.start()
        let wire = try sealDownlinkAudio(
            secret: secret, connectionID: 77, seq: 1, timestamp: 480, nonce: 1,
            payload: Data([0x01, 0x02, 0x03, 0x04]))
        try await phoneSocket.send(
            wire, to: DatagramEndpoint(host: "192.168.43.2", port: receiver.dataPort))

        let gotFirst = await waitUntil { await receiver.currentStats().decodedFrames == 1 }
        XCTAssertTrue(gotFirst)

        await receiver.stop()
        // stop 返回时读循环与控制口排空任务必须已彻底退出，流必然可立刻读完结束且停止计数与最终统计一致。
        var drained = 0
        for await _ in stream { drained += 1 }
        XCTAssertEqual(drained, 1)
        let stoppedNote = try XCTUnwrap(notes.snapshot().last { $0.topic == "carplay.udp_audio.stopped" })
        let finalStats = await receiver.currentStats()
        XCTAssertEqual(stoppedNote["packets"], "\(finalStats.packets)")
        XCTAssertEqual(stoppedNote["frames"], "\(finalStats.decodedFrames)")
        await phoneSocket.close()
    }

    func testUDPAudioReceiverSkipsDecodeWhileSinkSuspendedAndResumesCleanly() async throws {
        let network = InMemoryDatagramNetwork()
        let receiverHost = network.host("192.168.43.2")
        let phoneHost = network.host("192.168.43.1")
        let phoneSocket = try phoneHost.bind(port: 0, options: DatagramOptions())
        let secret = Data(repeating: 0x44, count: 32)
        let format = try CarPlayAudioFormat(bits: 0x80_0000)  // AAC-LC 48 kHz stereo
        let factory = CountingStubDecoderFactory()
        let notes = UDPNoteRecorder()
        let receiver = try CarPlayUDPAudioReceiver(
            datagrams: receiverHost,
            sharedSecret: secret,
            peerHost: "192.168.43.1",
            streamType: 102,
            audioType: "media",
            connectionID: 88,
            format: format,
            decoderFactory: factory,
            notes: notes)

        let stream = await receiver.start()
        let inbox = CarPlayTestStreamInbox(stream)
        defer { inbox.cancel() }
        let dst = DatagramEndpoint(host: "192.168.43.2", port: receiver.dataPort)

        // 1. 正常状态：包 照常解码并交付。
        try await phoneSocket.send(
            try sealDownlinkAudio(
                secret: secret, connectionID: 88, seq: 1, timestamp: 1024, nonce: 1,
                payload: Data([0xAA, 0xBB])),
            to: dst)
        _ = try await inbox.next(description: "恢复前第 1 包应正常解码出帧")
        XCTAssertEqual(factory.decodeCallCount(), 1)

        // 2. 无宿在收期间（setDecodingSuspended(true)）：包 / 跳过解码、不产出帧，但 RTP 计数与对表仍前进。
        await receiver.setDecodingSuspended(true)
        try await phoneSocket.send(
            try sealDownlinkAudio(
                secret: secret, connectionID: 88, seq: 2, timestamp: 2048, nonce: 2,
                payload: Data([0xCC, 0xDD])),
            to: dst)
        try await phoneSocket.send(
            try sealDownlinkAudio(
                secret: secret, connectionID: 88, seq: 3, timestamp: 3072, nonce: 3,
                payload: Data([0xEE, 0xFF])),
            to: dst)
        let sawSuspended = await waitUntil { await receiver.currentStats().suspendedPackets == 2 }
        XCTAssertTrue(sawSuspended)
        XCTAssertEqual(factory.decodeCallCount(), 1, "无宿接收期间不得继续调 AAC/Opus 解码器")
        let fb = await receiver.feedback(ntpTimestamp: 999)
        XCTAssertEqual(fb.sampleTime, 3072, "跳过解码期间反馈时钟仍须推进，不让手机误判音轨假死")

        // 3. 宿连回来（setDecodingSuspended(false)）：包 立刻恢复解码交付。
        await receiver.setDecodingSuspended(false)
        try await phoneSocket.send(
            try sealDownlinkAudio(
                secret: secret, connectionID: 88, seq: 4, timestamp: 4096, nonce: 4,
                payload: Data([0x11, 0x22])),
            to: dst)
        _ = try await inbox.next(description: "恢复后第 4 包应立即解码出帧")
        XCTAssertEqual(factory.decodeCallCount(), 2)
        let stats = await receiver.currentStats()
        XCTAssertEqual(stats.packets, 4)
        XCTAssertEqual(stats.decodedFrames, 2)
        XCTAssertEqual(stats.suspendedPackets, 2)

        await receiver.stop()
        let stoppedNote = try XCTUnwrap(notes.snapshot().last { $0.topic == "carplay.udp_audio.stopped" })
        XCTAssertEqual(stoppedNote["audioType"], "media")
        XCTAssertEqual(stoppedNote["forwards"], "1")
        XCTAssertEqual(stoppedNote["suspended"], "2", "暂停解码期间跳过的包数须写入 stopped 诊断记录")
        await phoneSocket.close()
    }

    func testStopAfterActiveStreamingReleasesAllFourListenersAndLeavesZeroPendingTimers() async throws {
        let clock = VirtualClock()
        let fabric = InMemoryFabric()
        let directory = InMemoryServiceDirectory()
        let network = InMemoryDatagramNetwork()
        let notes = UDPNoteRecorder()
        let accessory = CarPlayCrypto.generateEd25519()
        let controller = CarPlayCrypto.generateEd25519()
        let controllerID = Data("iphone-clean-stop".utf8)
        let config = CarPlaySameDeviceConfig(
            deviceName: "CastLink-CleanStop",
            accessoryLTSK: accessory.privateKey,
            accessoryLTPK: accessory.publicKey,
            knownControllers: [controllerID: controller.publicKey])
        let activator = NoopSameDeviceActivator()
        let source = CarPlaySameDeviceSource(
            identityStore: StaticImportedIdentityStore(),
            activator: activator,
            config: config)
        let env = RuntimeEnv(
            clock: clock, random: DeterministicRandom(), fabric: fabric,
            serviceBrowser: directory, serviceAdvertiser: directory,
            datagrams: network.host("192.168.43.2"), notes: notes)

        let frames = try await source.start(prefer: .hd1080p30, env: env)
        let phone = VirtualCarPlayPhone(
            controllerID: controllerID, controllerLTSK: controller.privateKey,
            accessoryLTPK: accessory.publicKey, streamConnectionID: 99)
        let startCode = Data([0x00, 0x00, 0x00, 0x01])
        let sps = Data([0x67, 0x42, 0xE0, 0x1E])
        let pps = Data([0x68, 0xCE, 0x38, 0x80])
        let idr = startCode + Data([0x65, 0x88, 0x01])
        _ = try await phone.project(
            env: env, host: "carplay-receiver", sps: sps, pps: pps, frames: [idr])
        for await frame in frames {
            if case .video = frame { break }
        }

        // 显式停止：所有 4 个监听口、定时器和活跃流必须全部释放。
        await source.stop()
        for await _ in frames {}
        let timersDrained = await waitUntil { clock.pendingDelays.isEmpty }
        XCTAssertTrue(timersDrained, "stop() 后不得残留定时器: \(clock.pendingDelays)")
        for endpoint in [
            config.controlEndpoint, config.mediaEndpoint, config.eventEndpoint, config.audioEndpoint,
        ] {
            let rebound = try fabric.listen(on: endpoint)
            await rebound.close()
        }
        XCTAssertTrue(notes.snapshot().contains { $0.topic == "carplay.same_device.stopped" })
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

    func testStaleDecodingSuspendGenerationCannotOverwriteNewerResume() async throws {
        let clock = VirtualClock()
        let net = InMemoryDatagramNetwork()
        let receiverNet = net.host("192.168.1.2")
        let senderNet = net.host("192.168.1.1")
        let sender = try senderNet.bind(port: 0, options: DatagramOptions())
        let secret = Data(repeating: 0x55, count: 32)
        let connectionID: UInt64 = 0xCAFE_BABE_0000_0039
        let decoderFactory = CountingStubDecoderFactory()

        let hooks = CarPlaySameDeviceMediaHooks.make(
            datagrams: receiverNet, clock: clock, decoderFactory: decoderFactory)
        let req = CarPlayMediaHooks.AudioRequest(
            call: 1, sharedSecret: secret, peerHost: "192.168.1.1", streamType: 102,
            audioType: "media", connectionID: connectionID, formatBits: 0x0040_0000,
            fields: .dict([:]))
        let channel = try XCTUnwrap(try hooks.makeAudio?(req))
        let frames = await channel.start()
        let inbox = CarPlayTestStreamInbox(frames)

        // 复现竞态：新音轨注册后，重连恢复(gen=2, false)先落到通道，控制线滞后的暂停(gen=1, true)后到。
        await channel.setDecodingSuspended(false, generation: 2)
        await channel.setDecodingSuspended(true, generation: 1)

        let p1 = try sealDownlinkAudio(
            secret: secret, connectionID: connectionID, seq: 1, timestamp: 1024, nonce: 1,
            payload: Data([0x11, 0x22]))
        try await sender.send(p1, to: DatagramEndpoint(host: "192.168.1.2", port: channel.dataPort))
        let f1 = try await inbox.next(description: "滞后 gen=1 暂停不得覆盖 gen=2 恢复，首包必须正常解码出帧")
        XCTAssertEqual(f1.payload, Data([0x11, 0x22, 0x00, 0x00]))
        XCTAssertEqual(decoderFactory.decodeCallCount(), 1)

        // 真正更新的 gen=3 暂停必须生效，跳过解码。
        await channel.setDecodingSuspended(true, generation: 3)
        let p2 = try sealDownlinkAudio(
            secret: secret, connectionID: connectionID, seq: 2, timestamp: 2048, nonce: 2,
            payload: Data([0x33, 0x44]))
        try await sender.send(p2, to: DatagramEndpoint(host: "192.168.1.2", port: channel.dataPort))
        let p2Received = await waitUntil {
            guard case .dict(let d)? = await channel.feedback(ntpTimestamp: 1) else { return false }
            return d["sampleTime"] == BinaryPlist.Value.integer(2048)
        }
        XCTAssertTrue(p2Received)
        XCTAssertEqual(decoderFactory.decodeCallCount(), 1, "gen=3 暂停期间不得调用解码器")

        // 之后 gen=4 恢复，再次正常出帧；滞后 gen=3 重放仍被忽略。
        await channel.setDecodingSuspended(false, generation: 4)
        await channel.setDecodingSuspended(true, generation: 3)
        let p3 = try sealDownlinkAudio(
            secret: secret, connectionID: connectionID, seq: 3, timestamp: 3072, nonce: 3,
            payload: Data([0x55, 0x66]))
        try await sender.send(p3, to: DatagramEndpoint(host: "192.168.1.2", port: channel.dataPort))
        let f3 = try await inbox.next(description: "gen=4 恢复后不得被重放的 gen=3 盖回暂停")
        XCTAssertEqual(f3.payload, Data([0x55, 0x66, 0x00, 0x00]))
        XCTAssertEqual(decoderFactory.decodeCallCount(), 2)

        await channel.stop()
        await sender.close()
    }

    func testAudioFeedbackDefaultLegacyAndOptInStandardSRFormat() async throws {
        let clock = VirtualClock()
        let net = InMemoryDatagramNetwork()
        let receiverNet = net.host("192.168.1.2")
        let senderNet = net.host("192.168.1.1")
        let sender = try senderNet.bind(port: 0, options: DatagramOptions())
        let secret = Data(repeating: 0x33, count: 32)
        let connectionID: UInt64 = 0x9876_5432_10AB_CDEF
        let ntp: UInt64 = 0x83AC_B7E7_1628_5800
        let pcmFormat = try CarPlayAudioFormat(bits: 0x0000_0008)  // 44100Hz 立体声 PCM

        // 1. 默认（关闭开关）：沿用既有 "sampleRate"（整数），不写 "sr" / "timestampRawNs"。
        let defaultHooks = CarPlaySameDeviceMediaHooks.make(
            datagrams: receiverNet, clock: clock)
        let req = CarPlayMediaHooks.AudioRequest(
            call: 1, sharedSecret: secret, peerHost: "192.168.1.1", streamType: 102,
            audioType: "media", connectionID: connectionID, formatBits: 0x0000_0008,
            fields: .dict([:]))
        let defaultChannel = try XCTUnwrap(try defaultHooks.makeAudio?(req))
        _ = await defaultChannel.start()

        clock.advance(by: .milliseconds(25))
        let pkt = try sealDownlinkAudio(
            secret: secret, connectionID: connectionID, seq: 1, timestamp: 1024, nonce: 1,
            payload: Data([0x00, 0x01, 0x00, 0x02]))
        try await sender.send(
            pkt, to: DatagramEndpoint(host: "192.168.1.2", port: defaultChannel.dataPort))
        let defaultUpdated = await waitUntil {
            guard case .dict(let d)? = await defaultChannel.feedback(ntpTimestamp: ntp) else {
                return false
            }
            return d["sampleTime"] == BinaryPlist.Value.integer(1024)
        }
        XCTAssertTrue(defaultUpdated)
        if case .dict(let d)? = await defaultChannel.feedback(ntpTimestamp: ntp) {
            XCTAssertEqual(d["type"], BinaryPlist.Value.integer(102))
            XCTAssertEqual(d["sampleRate"], BinaryPlist.Value.integer(Int64(pcmFormat.sampleRate)))
            XCTAssertNil(d["sr"], "默认开关关闭时不应改变既有的 sampleRate 字段")
            XCTAssertNil(d["timestampRawNs"])
            XCTAssertEqual(d["timestamp"], BinaryPlist.Value.uint64(ntp))
            XCTAssertEqual(d["streamConnectionID"], BinaryPlist.Value.uint64(connectionID))
        } else {
            XCTFail("默认反馈应为字典")
        }
        await defaultChannel.stop()

        // 2. 显式开启 usesStandardAudioFeedback：发 "sr"（浮点）并附带收包单调纳秒 "timestampRawNs"。
        let v2Hooks = CarPlaySameDeviceMediaHooks.make(
            datagrams: receiverNet, clock: clock, usesStandardAudioFeedback: true)
        let v2Channel = try XCTUnwrap(try v2Hooks.makeAudio?(req))
        _ = await v2Channel.start()

        // 尚未收到首包时：只带 type 与浮点 sr，不带 sampleTime / timestampRawNs。
        if case .dict(let initial)? = await v2Channel.feedback(ntpTimestamp: ntp) {
            XCTAssertEqual(initial["type"], BinaryPlist.Value.integer(102))
            XCTAssertEqual(initial["sr"], BinaryPlist.Value.real(Double(pcmFormat.sampleRate)))
            XCTAssertNil(initial["sampleRate"])
            XCTAssertNil(initial["sampleTime"])
            XCTAssertNil(initial["timestampRawNs"])
        } else {
            XCTFail("V2 初始反馈应为字典")
        }

        clock.advance(by: .milliseconds(15))
        let expectedRawNs = clock.now().nanos
        try await sender.send(
            pkt, to: DatagramEndpoint(host: "192.168.1.2", port: v2Channel.dataPort))
        let v2Updated = await waitUntil {
            guard case .dict(let d)? = await v2Channel.feedback(ntpTimestamp: ntp) else {
                return false
            }
            return d["sampleTime"] == BinaryPlist.Value.integer(1024)
        }
        XCTAssertTrue(v2Updated)
        if case .dict(let d)? = await v2Channel.feedback(ntpTimestamp: ntp) {
            XCTAssertEqual(d["type"], BinaryPlist.Value.integer(102))
            XCTAssertEqual(d["sr"], BinaryPlist.Value.real(Double(pcmFormat.sampleRate)))
            XCTAssertNil(d["sampleRate"])
            XCTAssertEqual(d["sampleTime"], BinaryPlist.Value.integer(1024))
            XCTAssertEqual(d["timestamp"], BinaryPlist.Value.uint64(ntp))
            XCTAssertEqual(d["streamConnectionID"], BinaryPlist.Value.uint64(connectionID))
            XCTAssertEqual(d["timestampRawNs"], BinaryPlist.Value.integer(expectedRawNs))
        } else {
            XCTFail("V2 收包后反馈应为字典")
        }

        await v2Channel.stop()
        await sender.close()
    }

    func testVideoBackpressureDefaultOffIsNoopAndOptInPausesOnlyMediaWithCapAndCooldown()
        async throws
    {
        let accessory = CarPlayCrypto.generateEd25519()
        let controller = CarPlayCrypto.generateEd25519()
        let controllerID = Data("iphone-bp".utf8)
        let sps = SyntheticH264.sps(displayWidth: 1920, displayHeight: 1080)
        let pps = SyntheticH264.pps
        let idr = Data([0, 0, 0, 1, 0x65, 0x88, 0x01])

        // 1. 默认关闭（enablesVideoBackpressure = false）：调用 setVideoBackpressure 不得触碰任何连接读状态，也不挂定时器。
        do {
            let clock = VirtualClock()
            let spy = PauseSpyFabric(inner: InMemoryFabric())
            let notes = UDPNoteRecorder()
            let env = RuntimeEnv(
                clock: clock, random: DeterministicRandom(), fabric: spy, notes: notes)
            let source = CarPlayLoopbackSource(
                accessoryID: Data("acc-bp-off".utf8),
                accessoryLTSK: accessory.privateKey,
                accessoryLTPK: accessory.publicKey,
                knownControllers: [controllerID: controller.publicKey])
            let frames = try await source.start(prefer: .hd1080p30, env: env)
            let drain = Task { for await _ in frames {} }

            let phone = StreamingCarPlayPhone(
                controllerID: controllerID, controllerLTSK: controller.privateKey,
                accessoryLTPK: accessory.publicKey, streamConnectionID: 1)
            try await phone.connect(env: env, host: "carplay-receiver", sps: sps, pps: pps) { _ in }
            try await phone.send(idr)
            let gotPic = await waitUntil {
                notes.snapshot().contains {
                    $0.topic == "carplay.receiver.video" && $0["event"] == "firstPicture"
                }
            }
            XCTAssertTrue(gotPic)

            let timersBefore = clock.scheduledCount
            await source.setVideoBackpressure(true)
            await source.setVideoBackpressure(false)
            XCTAssertEqual(spy.recordedPauses().count, 0, "默认关闭时不得调用任何 transport.setReadingPaused")
            XCTAssertEqual(clock.scheduledCount, timersBefore, "默认关闭时不得新增任何定时器")

            await phone.close()
            await source.stop()
            drain.cancel()
            XCTAssertFalse(
                notes.snapshot().contains { $0.topic == "carplay.receiver.video_backpressure" })
        }

        // 2. 显式开启（videoBackpressureEnabled = true）：仅暂停 media 连接，不碰 control/event；
        // 支持主动恢复、1 s 上限自动放开、1 s 冷静期拦截、结束汇总记账且零定时器残留。
        do {
            let clock = VirtualClock()
            let spy = PauseSpyFabric(inner: InMemoryFabric())
            let notes = UDPNoteRecorder()
            let env = RuntimeEnv(
                clock: clock, random: DeterministicRandom(), fabric: spy, notes: notes)
            let source = CarPlayLoopbackSource(
                accessoryID: Data("acc-bp-on".utf8),
                accessoryLTSK: accessory.privateKey,
                accessoryLTPK: accessory.publicKey,
                knownControllers: [controllerID: controller.publicKey],
                videoBackpressureEnabled: true,
                videoBackpressureMaxPause: .seconds(1),
                videoBackpressureCooldown: .seconds(1))
            let frames = try await source.start(prefer: .hd1080p30, env: env)
            let drain = Task { for await _ in frames {} }

            let phone = StreamingCarPlayPhone(
                controllerID: controllerID, controllerLTSK: controller.privateKey,
                accessoryLTPK: accessory.publicKey, streamConnectionID: 2)
            try await phone.connect(env: env, host: "carplay-receiver", sps: sps, pps: pps) { _ in }
            try await phone.send(idr)
            let gotPic = await waitUntil {
                notes.snapshot().contains {
                    $0.topic == "carplay.receiver.video" && $0["event"] == "firstPicture"
                }
            }
            XCTAssertTrue(gotPic)

            // 第一次：主动暂停 300 ms 后主动恢复。
            await source.setVideoBackpressure(true)
            XCTAssertEqual(spy.recordedPauses().map(\.endpoint), ["carplay-receiver:7100"])
            XCTAssertEqual(spy.recordedPauses().map(\.paused), [true])
            clock.advance(by: .milliseconds(300))
            await source.setVideoBackpressure(false)
            XCTAssertEqual(spy.recordedPauses().map(\.paused), [true, false])

            // 第二次：持续积压满 1 s 上限自动放开（capped=1），且 1 s 冷静期内不再暂停。
            let beforeCap = clock.scheduledCount
            await source.setVideoBackpressure(true)
            let capArmed = await waitUntil {
                clock.scheduledCount > beforeCap && clock.pendingDelays.contains(.seconds(1))
            }
            XCTAssertTrue(capArmed)
            clock.advance(by: .seconds(1))
            let capReleased = await waitUntil { spy.recordedPauses().last?.paused == false }
            XCTAssertTrue(capReleased, "超过单次停读上限必须自动恢复读取")

            // 冷静期内再次请求暂停应被忽略。
            let countInCooldown = spy.recordedPauses().count
            clock.advance(by: .milliseconds(500))
            await source.setVideoBackpressure(true)
            XCTAssertEqual(spy.recordedPauses().count, countInCooldown, "冷静期内不得立刻再次停读")

            // 满 1 s 冷静期后允许再次暂停；随后挂断连接应自动放开并记汇总。
            clock.advance(by: .milliseconds(600))
            await source.setVideoBackpressure(true)
            XCTAssertEqual(spy.recordedPauses().last?.paused, true)
            XCTAssertTrue(
                spy.recordedPauses().allSatisfy { $0.endpoint == "carplay-receiver:7100" },
                "停读背压只能作用于画面口，绝不触碰控制/事件/音频口")

            await phone.close()
            let sawSummary = await waitUntil {
                notes.snapshot().contains { $0.topic == "carplay.receiver.video_backpressure" }
            }
            XCTAssertTrue(sawSummary, "视频连接结束后应输出 carplay.receiver.video_backpressure 汇总")
            let summary = try XCTUnwrap(
                notes.snapshot().first { $0.topic == "carplay.receiver.video_backpressure" })
            XCTAssertEqual(summary["pauses"], "3")
            XCTAssertEqual(summary["capped"], "1")
            XCTAssertEqual(summary["maxPauseMs"], "1000")
            XCTAssertEqual(spy.recordedPauses().last?.paused, false, "视频连接收尾必须恢复读取状态")

            await source.stop()
            drain.cancel()
            let drained = await waitUntil { clock.pendingDelays.isEmpty }
            XCTAssertTrue(drained, "stop() 后不得残留背压定时器")
        }
    }

    /// 同一条视频连接上，第 1 次暂停的封顶定时器回调若在刚被取消前已经触发、其异步任务晚到 actor，
    /// 不得误杀紧接着开启的第 2 次暂停，也不得误计 capped 或强行打入冷静期。
    func testStaleBackpressureCapCallbackCannotKillASubsequentPause() async throws {
        final class CapturingCapClock: TimeSource, @unchecked Sendable {
            private let inner = VirtualClock()
            private let lock = NSLock()
            private var captured: [@Sendable () -> Void] = []

            private final class NoopToken: CancelToken, @unchecked Sendable {
                func cancel() {}
            }

            func now() -> Instant { inner.now() }
            func advance(by span: TimeSpan) { inner.advance(by: span) }

            func schedule(after: TimeSpan, _ work: @escaping @Sendable () -> Void) -> any CancelToken {
                if after == .seconds(1) {
                    lock.withLock { captured.append(work) }
                    return NoopToken()
                }
                return inner.schedule(after: after, work)
            }

            func popCaptured() -> (@Sendable () -> Void)? {
                lock.withLock { captured.isEmpty ? nil : captured.removeFirst() }
            }
        }

        let accessory = CarPlayCrypto.generateEd25519()
        let controller = CarPlayCrypto.generateEd25519()
        let controllerID = Data("iphone-bp-race".utf8)
        let sps = SyntheticH264.sps(displayWidth: 1920, displayHeight: 1080)
        let pps = SyntheticH264.pps
        let idr = Data([0, 0, 0, 1, 0x65, 0x88, 0x01])

        let clock = CapturingCapClock()
        let spy = PauseSpyFabric(inner: InMemoryFabric())
        let notes = UDPNoteRecorder()
        let env = RuntimeEnv(
            clock: clock, random: DeterministicRandom(), fabric: spy, notes: notes)
        let source = CarPlayLoopbackSource(
            accessoryID: Data("acc-bp-race".utf8),
            accessoryLTSK: accessory.privateKey,
            accessoryLTPK: accessory.publicKey,
            knownControllers: [controllerID: controller.publicKey],
            videoBackpressureEnabled: true,
            videoBackpressureMaxPause: .seconds(1),
            videoBackpressureCooldown: .seconds(1))
        let frames = try await source.start(prefer: .hd1080p30, env: env)
        let drain = Task { for await _ in frames {} }

        let phone = StreamingCarPlayPhone(
            controllerID: controllerID, controllerLTSK: controller.privateKey,
            accessoryLTPK: accessory.publicKey, streamConnectionID: 3)
        try await phone.connect(env: env, host: "carplay-receiver", sps: sps, pps: pps) { _ in }
        try await phone.send(idr)
        let gotPic = await waitUntil {
            notes.snapshot().contains {
                $0.topic == "carplay.receiver.video" && $0["event"] == "firstPicture"
            }
        }
        XCTAssertTrue(gotPic)

        // 1. 开启第 1 次暂停（捕下它的封顶回调），500 ms 后正常恢复，100 ms 后紧接着开启第 2 次暂停。
        await source.setVideoBackpressure(true)
        let firstCap = try XCTUnwrap(clock.popCaptured())
        clock.advance(by: .milliseconds(500))
        await source.setVideoBackpressure(false)
        clock.advance(by: .milliseconds(100))
        await source.setVideoBackpressure(true)
        let secondCap = try XCTUnwrap(clock.popCaptured())
        XCTAssertEqual(spy.recordedPauses().map(\.paused), [true, false, true])

        // 2. 触发第 1 次暂停遗留的封顶回调（模拟定时器刚过点、Task 晚到）：第 2 次暂停必须不受影响。
        clock.advance(by: .milliseconds(400))
        firstCap()
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(
            spy.recordedPauses().map(\.paused), [true, false, true],
            "第 1 次暂停遗留的封顶回调不得提前解除第 2 次暂停")

        // 3. 第 2 次暂停自己的封顶回调到点后仍能正常解除并记 capped=1。
        clock.advance(by: .milliseconds(600))
        secondCap()
        let secondCapped = await waitUntil {
            spy.recordedPauses().map(\.paused) == [true, false, true, false]
        }
        XCTAssertTrue(secondCapped, "第 2 次暂停自己的封顶回调应正常生效")

        await phone.close()
        let sawSummary = await waitUntil {
            notes.snapshot().contains { $0.topic == "carplay.receiver.video_backpressure" }
        }
        XCTAssertTrue(sawSummary)
        let summary = try XCTUnwrap(
            notes.snapshot().first { $0.topic == "carplay.receiver.video_backpressure" })
        XCTAssertEqual(summary["pauses"], "2")
        XCTAssertEqual(summary["capped"], "1")
        XCTAssertEqual(summary["maxPauseMs"], "1000")

        await source.stop()
        drain.cancel()
    }

    /// 监听口意外结束（`listener.lost != nil`）时按退避表重听原端口；
    /// 1) 第 1 次重听撞 addressInUse、第 2 次成功 → 无缝续接新连接并正常出画；
    /// 2) 3 次重听全败 → 不空转 30 秒，立即发 listenerLost 并结束内容源帧流；
    /// 3) 正常 stop（`lost == nil`）→ 绝不触发重听。
    func testListenerLossRebindsOnSamePortOrEndsSourceImmediatelyWithoutSpinning() async throws {
        let accessory = CarPlayCrypto.generateEd25519()
        let controller = CarPlayCrypto.generateEd25519()
        let controllerID = Data("iphone-listener64".utf8)
        let sps = SyntheticH264.sps(displayWidth: 1920, displayHeight: 1080)
        let pps = SyntheticH264.pps
        let idr = Data([0, 0, 0, 1, 0x65, 0x88, 0x01])

        // 1. 监听口坏掉后第 1 次重听遇 addressInUse、第 2 次成功 → 记 rebound attempt=2，新手机照常连入出画。
        do {
            let clock = VirtualClock()
            let fabric = DroppableListenerFabric(inner: InMemoryFabric())
            let notes = UDPNoteRecorder()
            let env = RuntimeEnv(
                clock: clock, random: DeterministicRandom(), fabric: fabric, notes: notes)
            let source = CarPlayLoopbackSource(
                accessoryID: Data("acc-l64-rebind".utf8),
                accessoryLTSK: accessory.privateKey,
                accessoryLTPK: accessory.publicKey,
                knownControllers: [controllerID: controller.publicKey])
            let frames = try await source.start(prefer: .hd1080p30, env: env)
            let drain = Task { for await _ in frames {} }

            fabric.failNextListens(on: "carplay-receiver:7000", count: 1)
            let beforeLoss = clock.scheduledCount
            await fabric.killListener(endpointID: "carplay-receiver:7000", loss: .failed)

            let armed1 = await waitUntil {
                clock.scheduledCount > beforeLoss && clock.pendingDelays.contains(.milliseconds(300))
            }
            XCTAssertTrue(armed1)
            let beforeAttempt2 = clock.scheduledCount
            clock.advance(by: .milliseconds(300))
            let armed2 = await waitUntil {
                clock.scheduledCount > beforeAttempt2
                    && clock.pendingDelays.contains(.milliseconds(600))
            }
            XCTAssertTrue(armed2)
            clock.advance(by: .milliseconds(600))

            let rebound = await waitUntil {
                notes.snapshot().contains {
                    $0.topic == "carplay.receiver.listener" && $0["name"] == "control"
                        && $0["event"] == "rebound" && $0["attempt"] == "2" && $0["loss"] == "failed"
                }
            }
            XCTAssertTrue(rebound, "第 2 次重听成功后应记 event=rebound attempt=2")

            let phone = StreamingCarPlayPhone(
                controllerID: controllerID, controllerLTSK: controller.privateKey,
                accessoryLTPK: accessory.publicKey, streamConnectionID: 1)
            try await phone.connect(env: env, host: "carplay-receiver", sps: sps, pps: pps) { _ in }
            try await phone.send(idr)
            let gotPic = await waitUntil {
                notes.snapshot().contains {
                    $0.topic == "carplay.receiver.video" && $0["event"] == "firstPicture"
                }
            }
            XCTAssertTrue(gotPic, "重听原端口后手机应能照常连入并出首帧")

            let listensBeforeStop = fabric.listenCount(on: "carplay-receiver:7000")
            await phone.close()
            await source.stop()
            drain.cancel()
            // 3. 正常 stop（lost == nil）不得触发任何重听。
            XCTAssertEqual(
                fabric.listenCount(on: "carplay-receiver:7000"), listensBeforeStop,
                "正常 stop() 关监听口（lost == nil）不得尝试重听")
        }

        // 2. 3 次重听全败 → CarPlaySameDeviceSource 立刻结束帧流并归 phoneDidNotReturn，不空转 30 秒。
        do {
            let clock = VirtualClock()
            let fabric = DroppableListenerFabric(inner: InMemoryFabric())
            let notes = UDPNoteRecorder()
            let env = RuntimeEnv(
                clock: clock, random: DeterministicRandom(), fabric: fabric, notes: notes)
            let config = CarPlaySameDeviceConfig(
                deviceName: "CastLink-L64",
                advertisesAirPlayService: false,
                accessoryLTSK: accessory.privateKey,
                accessoryLTPK: accessory.publicKey,
                knownControllers: [controllerID: controller.publicKey])
            let source = CarPlaySameDeviceSource(
                identityStore: StaticImportedIdentityStore(),
                activator: NoopSameDeviceActivator(),
                config: config)
            let frames = try await source.start(prefer: .hd1080p30, env: env)
            let streamEnded = Task {
                for await _ in frames {}
                return true
            }

            fabric.failNextListens(on: "carplay-receiver:7000", count: 10)
            var before = clock.scheduledCount
            await fabric.killListener(endpointID: "carplay-receiver:7000", loss: .gaveUpWaiting)

            for delay in CarPlayLoopbackSource.defaultListenerRebindDelays {
                let expected = before
                let armed = await waitUntil {
                    clock.scheduledCount > expected && clock.pendingDelays.contains(delay)
                }
                XCTAssertTrue(armed)
                before = clock.scheduledCount
                clock.advance(by: delay)
            }

            let finished = await streamEnded.value
            XCTAssertTrue(finished, "3 次重听均失败后内容源帧流必须立刻结束，不得空转 30 秒")
            let interruption = await source.endingAfterPicture()
            XCTAssertEqual(interruption, .phoneDidNotReturn)
            XCTAssertTrue(
                notes.snapshot().contains {
                    $0.topic == "carplay.receiver.listener" && $0["name"] == "control"
                        && $0["event"] == "lost" && $0["loss"] == "gaveUpWaiting"
                })
            XCTAssertTrue(
                notes.snapshot().contains {
                    $0.topic == "carplay.same_device.listener_lost" && $0["name"] == "control"
                        && $0["loss"] == "gaveUpWaiting"
                })
            let timersDrained = await waitUntil { clock.pendingDelays.isEmpty }
            XCTAssertTrue(timersDrained, "监听口不可恢复收场后不得残留定时器")
        }
    }

    func testSendMicrophoneWithoutUplinkPeerNotesOnceWithoutConsumingErrorBudget() async throws {
        let network = InMemoryDatagramNetwork()
        let receiverHost = network.host("192.168.43.2")
        let secret = Data(repeating: 0x33, count: 32)
        let pcm = try CarPlayAudioFormat(bits: 32768)

        let notesNoPeer = UDPNoteRecorder()
        let noPeer = try CarPlayUDPAudioReceiver(
            datagrams: receiverHost, sharedSecret: secret, peerHost: "192.168.43.1",
            streamType: 100, connectionID: 10, format: pcm, notes: notesNoPeer)
        _ = await noPeer.start()
        for _ in 0..<5 {
            await noPeer.sendMicrophone(Data(repeating: 0, count: 640))
        }
        let noPeerStats = await noPeer.currentStats()
        XCTAssertEqual(noPeerStats.uplinkErrors, 0, "未配置上行对端不应计入编码/发送失败计数或占用其额度")
        let micErrors = notesNoPeer.snapshot().filter {
            $0.topic == "carplay.udp_audio.mic_error" && $0["kind"] == "no_peer"
        }
        XCTAssertEqual(micErrors.count, 1, "未配置上行对端按类独立限频仅记 1 笔")
        await noPeer.stop()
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

private final class UDPNoteRecorder: DiagnosticNotes, @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [DiagnosticNote] = []

    func record(_ note: DiagnosticNote) {
        lock.withLock { entries.append(note) }
    }

    func snapshot() -> [DiagnosticNote] {
        lock.withLock { entries }
    }
}

private struct StubCompressedDecoderFactory: CarPlayAudioDecoderFactory {
    func makeDecoder(format: CarPlayAudioFormat) throws -> any CarPlayAudioStreamDecoder {
        StubDecoder()
    }

    private struct StubDecoder: CarPlayAudioStreamDecoder {
        func decode(_ payload: Data) throws -> Data {
            payload + Data([0x00, 0x00])
        }
    }
}

private final class CountingStubDecoderFactory: CarPlayAudioDecoderFactory, @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0

    func decodeCallCount() -> Int { lock.withLock { calls } }

    func makeDecoder(format: CarPlayAudioFormat) throws -> any CarPlayAudioStreamDecoder {
        Decoder { [self] in
            lock.withLock { calls += 1 }
        }
    }

    private struct Decoder: CarPlayAudioStreamDecoder {
        let onDecode: @Sendable () -> Void

        func decode(_ payload: Data) throws -> Data {
            onDecode()
            return payload + Data([0x00, 0x00])
        }
    }
}

private final class BurstOpusStubEncoder: CarPlayAudioStreamEncoder, @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0

    func encode(_ pcmLE16: Data) throws -> [Data] {
        let n = lock.withLock { () -> Int in
            calls += 1
            return calls
        }
        return n == 1 ? [] : [Data([0xAA, 0x01]), Data([0xAA, 0x02])]
    }
}

private struct StaticImportedIdentityStore: CarPlayIdentityStore {
    var status: CarPlayIdentityStatus { .imported(Date(timeIntervalSince1970: 0)) }
    var mountConfig: CarPlayIdentityMountConfig { CarPlayIdentityMountConfig() }
}

private struct NoopSameDeviceActivator: SameDeviceActivator {
    var isAvailable: Bool { true }
    func activate(request: SameDeviceActivationRequest) async throws -> any SameDeviceActivationHandle {
        Handle()
    }

    private struct Handle: SameDeviceActivationHandle {
        var events: AsyncStream<SameDeviceActivatorEvent> {
            AsyncStream { _ in }
        }
        func deactivate() async {}
    }
}

private final class PauseSpyFabric: TransportFabric, @unchecked Sendable {
    struct PauseCall: Sendable, Equatable {
        let endpoint: String
        let paused: Bool
    }

    private let inner: any TransportFabric
    private let lock = NSLock()
    private var calls: [PauseCall] = []

    init(inner: any TransportFabric) { self.inner = inner }

    func recordedPauses() -> [PauseCall] { lock.withLock { calls } }

    func connect(to endpoint: TransportEndpoint) async throws -> any Transport {
        try await inner.connect(to: endpoint)
    }

    func listen(on endpoint: TransportEndpoint) throws -> any TransportListener {
        let wrapped = try inner.listen(on: endpoint)
        return SpyListener(inner: wrapped, endpointID: endpoint.id) { [weak self] id, paused in
            self?.lock.withLock { self?.calls.append(PauseCall(endpoint: id, paused: paused)) }
        }
    }

    private final class SpyListener: TransportListener, @unchecked Sendable {
        let port: UInt16
        let connections: AsyncStream<any Transport>
        private let inner: any TransportListener

        init(
            inner: any TransportListener, endpointID: String,
            onPause: @escaping @Sendable (String, Bool) -> Void
        ) {
            self.inner = inner
            self.port = inner.port
            self.connections = AsyncStream { cont in
                let pump = Task {
                    for await transport in inner.connections {
                        cont.yield(
                            SpyTransport(inner: transport, endpointID: endpointID, onPause: onPause))
                    }
                    cont.finish()
                }
                cont.onTermination = { _ in pump.cancel() }
            }
        }

        func close() async { await inner.close() }
    }

    private final class SpyTransport: Transport, @unchecked Sendable {
        private let inner: any Transport
        private let endpointID: String
        private let onPause: @Sendable (String, Bool) -> Void

        init(
            inner: any Transport, endpointID: String,
            onPause: @escaping @Sendable (String, Bool) -> Void
        ) {
            self.inner = inner
            self.endpointID = endpointID
            self.onPause = onPause
        }

        var incoming: AsyncStream<Data> { inner.incoming }
        var peerAddress: String? { inner.peerAddress }
        var sendStalledMillis: Int? { inner.sendStalledMillis }
        func send(_ data: Data) async throws { try await inner.send(data) }
        func close() async { await inner.close() }
        func setReadingPaused(_ paused: Bool) {
            onPause(endpointID, paused)
            inner.setReadingPaused(paused)
        }
    }
}

private final class DroppableListenerFabric: TransportFabric, @unchecked Sendable {
    private let inner: any TransportFabric
    private let lock = NSLock()
    private var listeners: [String: DroppableListener] = [:]
    private var remainingFailures: [String: Int] = [:]
    private var listenCounts: [String: Int] = [:]

    init(inner: any TransportFabric) { self.inner = inner }

    func failNextListens(on endpointID: String, count: Int) {
        lock.withLock { remainingFailures[endpointID] = count }
    }

    func listenCount(on endpointID: String) -> Int {
        lock.withLock { listenCounts[endpointID, default: 0] }
    }

    func killListener(endpointID: String, loss: TransportListenerLoss) async {
        let target = lock.withLock { listeners[endpointID] }
        await target?.kill(loss: loss)
    }

    func connect(to endpoint: TransportEndpoint) async throws -> any Transport {
        try await inner.connect(to: endpoint)
    }

    func listen(on endpoint: TransportEndpoint) throws -> any TransportListener {
        let shouldFail = lock.withLock { () -> Bool in
            listenCounts[endpoint.id, default: 0] += 1
            let left = remainingFailures[endpoint.id, default: 0]
            guard left > 0 else { return false }
            remainingFailures[endpoint.id] = left - 1
            return true
        }
        if shouldFail { throw TransportError.addressInUse }
        let base = try inner.listen(on: endpoint)
        let wrapped = DroppableListener(inner: base)
        lock.withLock { listeners[endpoint.id] = wrapped }
        return wrapped
    }

    private final class DroppableListener: TransportListener, @unchecked Sendable {
        let port: UInt16
        let connections: AsyncStream<any Transport>
        private let inner: any TransportListener
        private let cont: AsyncStream<any Transport>.Continuation
        private let lock = NSLock()
        private var lossBox: TransportListenerLoss?

        var lost: TransportListenerLoss? { lock.withLock { lossBox } }

        init(inner: any TransportListener) {
            self.inner = inner
            self.port = inner.port
            var c: AsyncStream<any Transport>.Continuation!
            self.connections = AsyncStream { c = $0 }
            let continuation = c!
            self.cont = continuation
            let upstream = inner.connections
            let pump = Task {
                for await transport in upstream {
                    continuation.yield(transport)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in pump.cancel() }
        }

        func kill(loss: TransportListenerLoss) async {
            lock.withLock { lossBox = loss }
            await inner.close()
            cont.finish()
        }

        func close() async {
            await inner.close()
            cont.finish()
        }
    }
}
