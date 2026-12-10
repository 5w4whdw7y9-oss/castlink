import CastLinkCore
import CastLinkPorts
import EasyConnProtocol
import EasyConnSink
import Foundation
import Simulation
import XCTest

/// 业务口两条连接上的规矩（车机那一头在意的）：
///
/// - C2P 是车机发起的严格一问一答，但有 4 条命令车机发完**不读应答**。手机对它们回一个字节，
///   车机此后读到的每个应答都错一位（和早先「手机在 C2P 上主动发心跳」是同一种故障）。
/// - 车麦数据（`0x10060`）每一包都要回执，车机同步等着，等不到 10 秒就拆会话。
/// - P2C 上车机只认偶数的请求号；把回执号（奇数）发过去，车机回「不支持」。
///
/// 虚拟车机照这些规矩记账：手机多回的包记在 `mirror.unsolicitedC2P`，欠着的回包看
/// `unansweredC2P()`，不认得的 P2C 命令记在 `mirror.unsupportedP2C`。
final class EasyConnBusinessChannelRulesTests: XCTestCase {
    private struct Rig {
        let car: VirtualEasyConnCar
        let env: RuntimeEnv
        // 起播前垫的那段静音关掉：这里按包数核车机收到的声音。
        let sink = EasyConnReverseSink(audioCushion: nil)
        let peer = DiscoveredPeer(id: "car:10930", name: "亿连车机", sinkID: SinkID("easyconn.reverse"))

        init() {
            // 视频帧从不供给：车机一直在拉帧，会话一直活着。
            car = VirtualEasyConnCar(pullCount: 1)
            env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: InMemoryFabric())
            car.start(env: env)
        }

        func connect() async throws -> EasyConnReverseSession {
            let (sink, peer, env) = (self.sink, self.peer, self.env)
            let session = try await withTimeout("连上虚拟车机", seconds: 10) {
                try await sink.connect(to: peer, env: env)
            }
            return try XCTUnwrap(session as? EasyConnReverseSession)
        }

        /// 车机发一条要回包的命令，等到手机回了才返回（等不到算失败，不挂住）。
        func ask(_ command: UInt32, body: Data = Data(), _ what: String) async throws {
            let car = self.car
            try await withTimeout(what, seconds: 10) { await car.sendC2P(command, body) }
        }
    }

    /// 车机发完不读应答的 4 条命令（车辆信息、检查升级、取升级数据、取批量数据）：手机一个字节都不回。
    /// 之后车机照常问、手机照常答，一一对得上。
    /// 改之前：后三条被当成「没实现的请求」回了 `0x80000010`；别的版本车机可能会发这几条，须统一不回包。
    func testCommandsTheCarDoesNotReadAReplyForGetNone() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        for command: UInt32 in [0x102B0, 0x10310, 0x10320, 0x10330] {
            await rig.car.sendC2P(command, readsReply: false)
            // 每条单向命令后面跟一条要回包的：手机要是给单向命令回了包，这里对账就会错位。
            try await rig.ask(0x7000_0000, "手机应答 C2P 心跳")
        }
        try await rig.ask(
            EasyConnCarStatus.command, body: EasyConnCarStatus.encode(.ducked), "手机应答车机状态通知")
        try await rig.ask(0x10410, "手机应答一条它没实现的请求（回「不支持」）")

        let unsolicited = await rig.car.mirror.unsolicitedC2P
        XCTAssertEqual(unsolicited.map { String($0, radix: 16) }, [], "手机没有多回任何包")
        let unanswered = await rig.car.unansweredC2P()
        XCTAssertEqual(unanswered, [], "也没有欠着的回包")
        await session.teardown()
    }

    /// 虚拟车机自己的规矩：同一刻有好几件事各在 C2P 上发一条（到点的心跳、「已到后台」、按键……），每一条都等到
    /// 自己的那个应答，对账不错位。真车一次只有一问在路上；虚拟车机里这几件事是各跑各的，谁先记账谁先上线。
    ///
    /// 改之前记账和上线是两步、中间隔着一次挂起：两条的先后在这两步上反过来，手机按上线的先后应答，头一个应答
    /// 对不上队头、被记成「手机多回的」，队头那一条从此销不了账，最后一条永远等不到——场景用例停在车机
    /// 「回到前台」上、整个测试进程挂住（心跳和「已到后台」同在第 12.0 秒；挤着连跑 2160 遍撞到 5 遍）。
    func testRequestsTheCarSendsAtTheSameMomentEachGetTheirOwnReply() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        let car = rig.car
        // 两种命令掺着发：应答的命令号不一样，先后一反当场对不上。
        let status = EasyConnCarStatus.encode(.ducked)
        try await withTimeout("同一刻发的 200 条都等到了应答", seconds: 20) {
            await withTaskGroup(of: Void.self) { group in
                for index in 0..<200 {
                    group.addTask {
                        if index.isMultiple(of: 2) {
                            await car.sendC2P(0x7000_0000)
                        } else {
                            await car.sendC2P(EasyConnCarStatus.command, status)
                        }
                    }
                }
            }
        }
        let unsolicited = await car.mirror.unsolicitedC2P
        XCTAssertEqual(unsolicited.map { String($0, radix: 16) }, [], "没有哪个应答对不上队头")
        let unanswered = await car.unansweredC2P()
        XCTAssertEqual(unanswered, [], "也没有销不了账的")
        await session.teardown()
    }

    /// 车麦数据每一包都回执 `0x10061`。改之前不回：车机发完第一包就同步等着，10 秒后拆会话。
    func testEveryPacketOfCarMicrophoneDataIsAcknowledged() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        try await session.requestCarMic(
            EasyConnMicUplink.StartConfig(sampleRate: 16000, channel: .mono, format: .s16le))
        let microphone = session.carMicAudio
        let packets = try await withTimeout("两包车麦数据到了上层", seconds: 10) { () -> [Data] in
            var got: [Data] = []
            for await frame in microphone {
                got.append(frame.payload)
                if got.count == 2 { break }
            }
            return got
        }
        XCTAssertEqual(packets, [Data([0x11, 0x22, 0x33, 0x44]), Data([0x55, 0x66, 0x77, 0x88])])

        let car = rig.car
        try await waitUntil("两包都回执了", timeoutSeconds: 10) { await car.unansweredC2P().isEmpty }
        try await rig.ask(0x7000_0000, "之后的心跳照常对得上")
        let unsolicited = await rig.car.mirror.unsolicitedC2P
        XCTAssertEqual(unsolicited, [])
        await session.teardown()
    }

    /// 车机自定义数据（`0x10600`）不管里面是什么都回 `0x10601`，带回序号：车机发完同步等它，等不到
    /// 10 秒就拆会话。这版车机应用每 2 秒发一包 45 字节的（16 字节头 + 29 字节时间戳），头里的应答序号
    /// （第 12–15 字节）恒为 0。
    /// 改之前：应答序号为 0 才回 `0x10601`，不为 0 的不回，不足 16 字节的回「不支持」。
    func testCustomDataFromTheCarIsAlwaysAcknowledged() async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
        let config = EasyConnCapture.encode(EasyConnCapture.Config(width: 2016, height: 756))
        var timestamp = Data((0..<45).map { UInt8($0 + 1) })  // 45 字节，第 12–15 字节不为 0
        timestamp[0] = 0x2A
        let payloads: [Data] = [
            timestamp, Data([1, 2, 3, 4, 5]), Data(),
            EasyConnExtended.encode(EasyConnExtended.Envelope(subcommand: 0x99, response: 7)),
        ]

        final class ReplyLog: @unchecked Sendable {
            let lock = NSLock()
            var replies: [String] = []
            var done = false
        }
        let log = ReplyLog()
        fabric.serve(TransportEndpoint("car:10930")) { invite in
            Task {
                guard let ch = await EasyConnReverseEdgeTests.bringUpCar(fabric, invite) else { return }
                try? await ch.ctrl.send(EasyConnFraming.control(0x10, config))
                for (index, payload) in payloads.enumerated() {
                    try? await ch.c2p.send(
                        EasyConnFraming.business(EasyConnExtended.command, payload, extra: UInt32(30 + index))
                    )
                    let reply = try? await ch.c2pReader.nextBusiness()
                    let text = reply.map { "0x\(String($0.command, radix: 16)) 序号 \($0.extra)" } ?? "连接断了"
                    log.lock.withLock { log.replies.append(text) }
                }
                log.lock.withLock { log.done = true }
            }
        }
        let sink = EasyConnReverseSink()
        let peer = DiscoveredPeer(id: "car:10930", name: "手写车机", sinkID: sink.id)
        let session = try await withTimeout("连上手写车机", seconds: 10) {
            try await sink.connect(to: peer, env: env)
        }
        try await waitUntil("车机发完四包自定义数据", timeoutSeconds: 10) { log.lock.withLock { log.done } }
        await session.teardown()
        XCTAssertEqual(
            log.lock.withLock { log.replies },
            ["0x10601 序号 30", "0x10601 序号 31", "0x10601 序号 32", "0x10601 序号 33"])
    }

    /// C2P 上凡是没有专门处理、又不是单向命令的请求，一律回「不支持」（`0x80000010`，带回序号），不看
    /// 命令号长什么样：车机发完同步等应答，等不到 10 秒就拆会话。
    /// 改之前只回 `0x0001xxxx` 的偶数号，漏了 `0x70000030`（车机上用输入法选词时发的）。
    /// P2C 上相反：到手机这头的是车机对我们请求的应答，同样的号在那条连接上一个字节都不回。
    func testAnyRequestOnC2PWithoutAHandlerIsAnsweredUnsupportedWhateverItsNumber() async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
        let config = EasyConnCapture.encode(EasyConnCapture.Config(width: 2016, height: 756))
        // 输入法选词（8 字节体）、一条没实现的普通请求、别的号段的、奇数号的。
        let requests: [(command: UInt32, body: Data)] = [
            (0x7000_0030, EasyConnFraming.le(0) + EasyConnFraming.le(2)), (0x10410, Data()),
            (0x5000_0002, Data([1, 2, 3])), (0x10FF1, Data()), (0x0000_0002, Data()),
        ]

        final class ReplyLog: @unchecked Sendable {
            let lock = NSLock()
            var onC2P: [String] = []
            var onP2C: [String] = []
            var done = false
        }
        let log = ReplyLog()
        @Sendable func describe(_ reply: EasyConnFraming.Packet?) -> String {
            reply.map { "0x\(String($0.command, radix: 16)) 序号 \($0.extra) 体 \($0.body.count)" } ?? "连接断了"
        }
        fabric.serve(TransportEndpoint("car:10930")) { invite in
            Task {
                guard let ch = await EasyConnReverseEdgeTests.bringUpCar(fabric, invite) else { return }
                try? await ch.ctrl.send(EasyConnFraming.control(0x10, config))
                for (index, request) in requests.enumerated() {
                    try? await ch.c2p.send(
                        EasyConnFraming.business(request.command, request.body, extra: UInt32(50 + index)))
                    let reply = try? await ch.c2pReader.nextBusiness()
                    log.lock.withLock { log.onC2P.append(describe(reply)) }
                }
                // P2C 上发同样的几个号，最后跟一个手机一定会答的心跳：读到的第一个包就该是心跳的应答。
                let p2cReader = ChannelReader(ch.p2c)
                for (index, request) in requests.enumerated() {
                    try? await ch.p2c.send(
                        EasyConnFraming.business(request.command, request.body, extra: UInt32(70 + index)))
                }
                try? await ch.p2c.send(EasyConnFraming.business(0x7000_0000, extra: 99))
                let first = try? await p2cReader.nextBusiness()
                log.lock.withLock {
                    log.onP2C.append(describe(first))
                    log.done = true
                }
            }
        }
        let sink = EasyConnReverseSink()
        let peer = DiscoveredPeer(id: "car:10930", name: "手写车机", sinkID: sink.id)
        let session = try await withTimeout("连上手写车机", seconds: 10) {
            try await sink.connect(to: peer, env: env)
        }
        try await waitUntil("车机问完了", timeoutSeconds: 10) { log.lock.withLock { log.done } }
        await session.teardown()
        XCTAssertEqual(
            log.lock.withLock { log.onC2P },
            [
                "0x80000010 序号 50 体 0", "0x80000010 序号 51 体 0", "0x80000010 序号 52 体 0",
                "0x80000010 序号 53 体 0", "0x80000010 序号 54 体 0",
            ])
        XCTAssertEqual(log.lock.withLock { log.onP2C }, ["0x70000001 序号 99 体 0"], "P2C 上那几个号都没有回")
    }

    /// 控制口、视频口的包头后 4 字节，车机写的是手机报的 token（我们报 0）。读到不是 0 的：照常应答、
    /// 会话继续，但记一笔（带上这个值，一条会话只记一次）——token 非 0 时车机会把每帧画面的前 4 字节
    /// 和它异或，画面会黑，诊断文件里得看得出原因。以前这种包头直接判成坏包、连接断掉。
    func testANonZeroHeaderTrailerIsNotedOnceAndTheSessionCarriesOn() async throws {
        let fabric = InMemoryFabric()
        let notes = RecordingNotes()
        let env = RuntimeEnv(
            clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric, notes: notes)
        let config = EasyConnCapture.encode(EasyConnCapture.Config(width: 1908, height: 672))
        @Sendable func withTrailer(_ command: UInt32, _ trailer: UInt32) -> Data {
            var packet = EasyConnFraming.control(command)
            packet.replaceSubrange(
                (packet.startIndex + 4)..<(packet.startIndex + 8), with: EasyConnFraming.le(trailer))
            return packet
        }

        final class Seen: @unchecked Sendable {
            let lock = NSLock()
            var started: UInt32?
            var pulled: [Data] = []
        }
        let seen = Seen()
        fabric.serve(TransportEndpoint("car:10930")) { invite in
            Task {
                guard let ch = await EasyConnReverseEdgeTests.bringUpCar(fabric, invite) else { return }
                let ctrl = ChannelReader(ch.ctrl)
                let media = ChannelReader(ch.media)
                try? await ch.ctrl.send(EasyConnFraming.control(0x10, config))
                _ = try? await ctrl.nextControl()  // 0x11
                try? await ch.ctrl.send(withTrailer(0x70, 0x1234_5678))
                let reply = try? await ctrl.nextControl()
                seen.lock.withLock { seen.started = reply?.command }
                // 连拉两次：每次的包头里都带着那个值。
                for _ in 0..<2 {
                    try? await ch.media.send(withTrailer(0x72, 0x1234_5678))
                    guard let frame = await media.readPulledFrame() else { return }
                    seen.lock.withLock { seen.pulled.append(frame) }
                }
            }
        }
        let sink = EasyConnReverseSink(prefetch: 0, pullHoldNanos: 0)
        let peer = DiscoveredPeer(id: "car:10930", name: "手写车机", sinkID: sink.id)
        let session = try await withTimeout("连上手写车机", seconds: 10) {
            try await sink.connect(to: peer, env: env)
        }
        let keyframe = VideoFrame(
            codec: .h264, annexB: SyntheticH264.keyframe(displayWidth: 1904, displayHeight: 672),
            ptsNanos: 0, keyframe: true)
        try await session.send(.video(keyframe))
        try await session.send(.video(keyframe))
        try await waitUntil("带着那个值的两次拉帧请求照样拉到了画面", timeoutSeconds: 10) {
            seen.lock.withLock { seen.pulled.count == 2 && !seen.pulled[1].isEmpty }
        }
        XCTAssertEqual(seen.lock.withLock { seen.started }, 0x71, "启动请求照常应答")
        // 一次启动请求、两次拉帧请求都带着那个值，都处理过了：只记了一笔。
        let noted = notes.notes(about: "easyconn.control.trailer")
        XCTAssertEqual(noted.count, 1, "一条会话只记一次")
        XCTAssertEqual(noted.first?["command"], "0x70")
        XCTAssertEqual(noted.first?["value"], "0x12345678")
        await session.teardown()
    }

    /// 手机在 P2C 上会发的每一种东西，发的都是车机认得的请求号（偶数）。
    /// 改之前：除声音和车麦外，命令表里填的是回执号，车机一律回「不支持」。
    func testEverythingThePhoneSendsToTheCarIsARequestTheCarKnows() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        let tone = AudioFrame(
            encoding: .pcm, payload: Data([1, 0, 0, 0]), ptsNanos: 0, sampleRate: 48000, channels: 2)
        try await session.send(.audio(tone))
        // 等这一包真的播了（声音已经声明过），最后那一下「停声音」才会发 AudioStop。
        let car = rig.car
        try await waitUntil("第一包声音播了", timeoutSeconds: 10) { await car.recorder.audioCount() == 1 }
        let playing = NowPlayingInfo(
            status: 1, title: "歌", artist: "人", album: "集", albumArtist: "人", lengthMillis: 1000, page: 0,
            coverFormat: 2, coverData: Data([0xFF, 0xD8]))
        try await session.send(.meta(StreamMeta(.nowPlaying(playing))))
        try await session.sendPhoneCall(EasyConnPhoneCall.CallInfo(callType: 1, number: "10086", name: "移动"))
        try await session.sendVRText(EasyConnVRText.Info(plainText: "导航到公司"))
        try await session.sendInputStart(EasyConnInput.FieldInfo(rawText: "搜索"))
        try await session.sendInputText("公司")
        try await session.sendInputSelection(start: 0, stop: 2)
        try await session.cancelInput()
        try await session.sendHudPicture(EasyConnHudPicture.PictureInfo(data: Data([1, 2, 3])))
        try await session.sendHudPicture(EasyConnHudPicture.PictureInfo(data: Data([4, 5, 6])), kind: .lane)
        try await session.sendWeather(#"{"temp":26}"#)
        try await session.sendVRTips("请说出目的地")
        try await session.requestCarMic(EasyConnMicUplink.StartConfig(sampleRate: 16000))
        try await session.stopCarMic()
        await session.pauseAudio()

        // 最后一条（停声音）到了车机，前面的就都到了：P2C 是一条连接，按序到。
        try await waitUntil("停声音到了车机", timeoutSeconds: 10) { await car.mirror.audioStops == 1 }
        let unsupported = await rig.car.mirror.unsupportedP2C
        XCTAssertEqual(unsupported.map { String($0, radix: 16) }, [], "车机不认得的命令")
        let tips = await rig.car.vrTips.items
        XCTAssertEqual(tips, ["请说出目的地"], "按新命令号发的，车机照样解得出来")
        await session.teardown()
    }

    /// 虚拟车机自己的规矩：不认得的 P2C 命令记下来并回「不支持」，认得的回「请求号 + 1」。
    func testTheVirtualCarAnswersP2CTheWayTheRealOneDoes() async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
        let car = VirtualEasyConnCar(pullCount: 1)
        car.start(env: env)
        // 手工手机：自己走握手，好在 P2C 上发任意命令、读车机的回包。
        let phone = try await StalePhone.occupy(fabric)
        let p2c = phone.transports[1]
        let reader = ChannelReader(p2c)
        func exchange(_ command: UInt32) async throws -> UInt32? {
            try await p2c.send(EasyConnFraming.business(command, extra: 7))
            return try await withTimeout("车机回包", seconds: 10) { try await reader.nextBusiness()?.command }
        }
        let known = try await exchange(EasyConnCommand.P2C.musicStatus)
        XCTAssertEqual(known, EasyConnCommand.P2C.musicStatus + 1, "认得的请求回「请求号 + 1」")
        let receiptNumber = try await exchange(EasyConnCommand.P2C.musicStatus + 1)
        XCTAssertEqual(receiptNumber, 0x8000_0010, "把回执号当请求号发：不支持")
        let unsupported = await car.mirror.unsupportedP2C
        XCTAssertEqual(unsupported, [EasyConnCommand.P2C.musicStatus + 1])
        await phone.hangUp()
    }
}
