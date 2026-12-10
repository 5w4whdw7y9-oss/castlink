import BinaryPlist
import CarPlayLoopback
import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

/// CarPlay 接收端把声音和时钟同步交给外面去收（`CarPlayMediaHooks`）时，它管的那一半：口写进应答、
/// 通道的生死跟着通话走、解出来的声音进帧流、`/feedback` 的应答。
///
/// 真机上这两样走 UDP，真正收包、解密、解码的实现在别的模块里；这里的通道是假的（记着自己被起过、停过几次，
/// 用例叫它出声它才出声）。手机是脚本手机：在控制连接上 SETUP / TEARDOWN 各路声音、问 `/feedback`，声音本身不发。
final class CarPlayMediaHooksScenarioTests: XCTestCase {
    private static let width = 1280
    private static let height = 720
    private static let phoneAddress = "10.0.0.7"
    private static let phoneTimingPort = 5555

    // MARK: 假通道

    private final class FakeTiming: CarPlayTimingChannel, @unchecked Sendable {
        let localPort: UInt16
        let request: CarPlayMediaHooks.TimingRequest
        private let lock = NSLock()
        private var starts = 0
        private var stops = 0
        private var now: UInt64 = 0

        init(port: UInt16, request: CarPlayMediaHooks.TimingRequest) {
            localPort = port
            self.request = request
        }

        func start() async { lock.withLock { starts += 1 } }
        func currentNTPTimestamp() async -> UInt64 { lock.withLock { now } }
        func stop() async { lock.withLock { stops += 1 } }

        func setNow(_ value: UInt64) { lock.withLock { now = value } }
        var startCount: Int { lock.withLock { starts } }
        var stopCount: Int { lock.withLock { stops } }
    }

    private final class FakeAudio: CarPlayAudioChannel, @unchecked Sendable {
        /// 这条通道不守规矩的地方。
        struct Quirks {
            /// `start()` 卡着不返回，直到 `stop()`。
            var startHangsUntilStopped = false
            /// `stop()` 之后声音流不结束，还接着出声。
            var keepsTalkingAfterStop = false
            /// `/feedback` 里不报这一路。
            var reportsNoFeedback = false
            /// `stop()` 卡着不返回，直到用例放行（`letStopReturn()`）。
            var stopHangsUntilAllowed = false
        }

        let dataPort: UInt16
        let controlPort: UInt16
        let request: CarPlayMediaHooks.AudioRequest
        private let quirks: Quirks
        private let lock = NSLock()
        private let released = OneShotSignal()
        private let stopAllowed = OneShotSignal()
        private var continuation: AsyncStream<AudioFrame>.Continuation?
        private var starts = 0
        private var stops = 0
        private var asked: [UInt64] = []

        init(dataPort: UInt16, request: CarPlayMediaHooks.AudioRequest, quirks: Quirks) {
            self.dataPort = dataPort
            controlPort = dataPort + 1
            self.request = request
            self.quirks = quirks
        }

        func start() async -> AsyncStream<AudioFrame> {
            let (stream, continuation) = AsyncStream<AudioFrame>.makeStream()
            let alreadyStopped = lock.withLock { () -> Bool in
                starts += 1
                self.continuation = continuation
                return stops > 0
            }
            if alreadyStopped, !quirks.keepsTalkingAfterStop { continuation.finish() }
            if quirks.startHangsUntilStopped { _ = await released.wait() }
            return stream
        }

        func feedback(ntpTimestamp: UInt64) async -> BinaryPlist.Value? {
            lock.withLock { asked.append(ntpTimestamp) }
            if quirks.reportsNoFeedback { return nil }
            return .dict([
                "type": .integer(Int64(request.streamType)),
                "timestamp": .uint64(ntpTimestamp),
            ])
        }

        func stop() async {
            let continuation = lock.withLock { () -> AsyncStream<AudioFrame>.Continuation? in
                stops += 1
                return self.continuation
            }
            if !quirks.keepsTalkingAfterStop { continuation?.finish() }
            released.fire()
            if quirks.stopHangsUntilAllowed { _ = await stopAllowed.wait() }
        }

        /// 放行卡着的 `stop()`。
        func letStopReturn() { stopAllowed.fire() }

        /// 出一包声音，内容是 `[流类型, 记号]`。
        /// - Parameter lane: 通道自己给这一帧标的是哪一路（接收端不看它，按 SETUP 里的类型号重新标）。
        func speak(_ mark: UInt8, lane: AudioFrame.Lane = .main) {
            let continuation = lock.withLock { self.continuation }
            continuation?.yield(
                AudioFrame(
                    encoding: .pcm, payload: Data([UInt8(request.streamType), mark]), ptsNanos: 0,
                    sampleRate: 48000, channels: 2, lane: lane))
        }

        var startCount: Int { lock.withLock { starts } }
        var stopCount: Int { lock.withLock { stops } }
        var feedbackAskedAt: [UInt64] { lock.withLock { asked } }
    }

    /// 外面那一头：记下接收端要过的每一条通道。
    private final class FakeMedia: @unchecked Sendable {
        /// 带着一段说明的错误：诊断里只该留下它是哪一类，这段说明不该出现。
        struct CannotBind: Error {
            let detail = "WHY-IT-COULD-NOT-BIND"
        }

        private let lock = NSLock()
        private var madeTimings: [FakeTiming] = []
        private var madeAudio: [FakeAudio] = []
        private var failingTiming = false
        private var failingAudioTypes: Set<Int> = []
        private var nextQuirks = FakeAudio.Quirks()

        var hooks: CarPlayMediaHooks {
            CarPlayMediaHooks(
                makeTiming: { [self] request in
                    try lock.withLock {
                        if failingTiming { throw CannotBind() }
                        let channel = FakeTiming(port: UInt16(6000 + madeTimings.count), request: request)
                        madeTimings.append(channel)
                        return channel
                    }
                },
                makeAudio: { [self] request in
                    try lock.withLock {
                        if failingAudioTypes.contains(request.streamType) { throw CannotBind() }
                        let channel = FakeAudio(
                            dataPort: UInt16(6100 + 2 * madeAudio.count), request: request, quirks: nextQuirks
                        )
                        nextQuirks = FakeAudio.Quirks()
                        madeAudio.append(channel)
                        return channel
                    }
                })
        }

        var timings: [FakeTiming] { lock.withLock { madeTimings } }
        var audio: [FakeAudio] { lock.withLock { madeAudio } }
        func failTiming() { lock.withLock { failingTiming = true } }
        func failAudio(types: Set<Int>) { lock.withLock { failingAudioTypes = types } }
        /// 下一条声音通道带着这些毛病造出来。
        func nextAudio(_ quirks: FakeAudio.Quirks) { lock.withLock { nextQuirks = quirks } }
    }

    // MARK: 台子

    private struct Rig {
        let world = FaultWorld()
        let identities = CarPlayIdentities()
        let media = FakeMedia()
        let source: CarPlayLoopbackSource
        let sink = StagedSink()
        let log = SessionLog()
        let phone: ScriptedCarPlayPhone
        let run: Outcome<Void>

        /// - Parameter hooked: 接收端带不带外面的声音 / 时钟（不带就是默认的占位）。
        init(hooked: Bool = true) {
            let identities = self.identities
            let source = CarPlayLoopbackSource(
                accessoryID: identities.accessoryID, accessoryLTSK: identities.accessoryLTSK,
                accessoryLTPK: identities.accessoryLTPK,
                knownControllers: [identities.controllerID: identities.controllerLTPK],
                media: hooked ? media.hooks : CarPlayMediaHooks())
            let (sink, log, env) = (self.sink, self.log, world.env)
            let peer = sink.peer
            self.source = source
            phone = Rig.makePhone(world, identities)
            run = Outcome {
                try await SessionCoordinator().run(
                    source: source, sink: sink, peer: peer, env: env, maxReconnects: 0,
                    onEvent: { log.record($0) })
            }
        }

        /// 一部手机：从它自己的地址连过来，第一段 SETUP 里报它对表的口。
        static func makePhone(_ world: FaultWorld, _ identities: CarPlayIdentities) -> ScriptedCarPlayPhone {
            var manners = ScriptedCarPlayPhone.Manners()
            manners.timingPort = CarPlayMediaHooksScenarioTests.phoneTimingPort
            return ScriptedCarPlayPhone(
                fabric: world.wire.host(CarPlayMediaHooksScenarioTests.phoneAddress), identities: identities,
                manners: manners)
        }

        func ready() async throws {
            let (log, sink) = (self.log, self.sink)
            try await waitUntil("内容源启动、接收端开始监听") { log.count("streaming") == 1 && sink.sessions.count == 1 }
        }

        var session: StagedSession { sink.sessions[0] }

        func call() async throws -> ScriptedCarPlayPhone.Call {
            try await phone.call(
                width: CarPlayMediaHooksScenarioTests.width, height: CarPlayMediaHooksScenarioTests.height)
        }

        /// 手机起一路声音，等外面那条通道被叫起来，返回它。
        func startAudio(
            _ call: ScriptedCarPlayPhone.Call, type: Int, audioType: String = "media", streamID: UInt64 = 9,
            formatBits: UInt64 = 0x40_0000, writing: ScriptedCarPlayPhone.StreamNumberWriting = .unsigned,
            file: StaticString = #filePath, line: UInt = #line
        ) async throws -> FakeAudio {
            let before = media.audio.count
            let ports = try await phone.startAudio(
                call, type: type, audioType: audioType, streamID: streamID, formatBits: formatBits,
                writing: writing)
            XCTAssertEqual(media.audio.count, before + 1, "接收端为这一路向外面要了一条通道", file: file, line: line)
            let channel = try XCTUnwrap(media.audio.last, file: file, line: line)
            XCTAssertEqual(ports?.dataPort, Int(channel.dataPort), "应答里是这条通道的数据口", file: file, line: line)
            XCTAssertEqual(
                ports?.controlPort, Int(channel.controlPort), "应答里是这条通道的控制口", file: file, line: line)
            XCTAssertEqual(ports?.streamConnectionID, streamID, "应答里原样回填了流号", file: file, line: line)
            XCTAssertEqual(ports?.echoedAsSent, true, "回填的流号照手机发来的写法写的", file: file, line: line)
            try await waitUntil("这条通道被叫起来", file: file, line: line) { channel.startCount == 1 }
            return channel
        }

        /// 等接收端收到的声音正好是这些（内容 `[流类型, 记号]`）。
        func assertSound(
            _ expected: [[UInt8]], _ what: String, file: StaticString = #filePath, line: UInt = #line
        ) async throws {
            let session = self.session
            try await waitUntil("\(what)：收到 \(expected.count) 包声音", file: file, line: line) {
                session.audioPayloads.count >= expected.count
            }
            XCTAssertEqual(session.audioPayloads.map { [UInt8]($0) }, expected, what, file: file, line: line)
        }

        func finish(_ what: String, file: StaticString = #filePath, line: UInt = #line) async throws {
            run.cancel()
            await source.stop()
            let run = self.run
            try await waitForWindDown(run, "\(what)：喊停后收尾", file: file, line: line)
            await phone.shutdown()
            for (index, channel) in media.audio.enumerated() {
                XCTAssertGreaterThanOrEqual(
                    channel.stopCount, 1, "\(what)：喊停之后第 \(index) 条声音通道还没停", file: file, line: line)
            }
            for (index, channel) in media.timings.enumerated() {
                XCTAssertGreaterThanOrEqual(
                    channel.stopCount, 1, "\(what)：喊停之后第 \(index) 条时钟通道还没停", file: file, line: line)
            }
            await world.assertNothingLeftBehind(what, file: file, line: line)
        }
    }

    // MARK: 口和声音

    /// 外面给了时钟和声音：第一段 SETUP 的应答里是时钟通道的口，声音那一路 SETUP 的应答里是声音通道的两个口；
    /// 外面拿到的是这一通的密钥、手机的地址和它报的参数；通道解出来的声音进帧流，画面照常。
    func testThePortsComeFromOutsideAndTheSoundReachesTheSink() async throws {
        let rig = Rig()
        try await rig.ready()
        let call = try await rig.call()

        let timing = try XCTUnwrap(rig.media.timings.first)
        XCTAssertEqual(rig.media.timings.count, 1)
        XCTAssertEqual(call.receiverTimingPort, Int(timing.localPort), "应答里的对表口是外面那条通道的")
        XCTAssertEqual(timing.request.call, 1)
        XCTAssertEqual(timing.request.peerHost, Self.phoneAddress)
        XCTAssertEqual(timing.request.peerTimingPort, Self.phoneTimingPort)
        XCTAssertEqual(timing.startCount, 1, "应答发出去之前就起来了")

        let sound = try await rig.startAudio(
            call, type: 102, audioType: "media", streamID: 77, formatBits: 0x40_0000)
        XCTAssertEqual(sound.request.call, 1)
        XCTAssertEqual(sound.request.sharedSecret, call.sharedSecret, "这一通配对验证得出的密钥")
        XCTAssertEqual(sound.request.peerHost, Self.phoneAddress)
        XCTAssertEqual(sound.request.streamType, 102)
        XCTAssertEqual(sound.request.audioType, "media")
        XCTAssertEqual(sound.request.connectionID, 77)
        XCTAssertEqual(sound.request.formatBits, 0x40_0000)
        guard case .dict(let fields) = sound.request.fields else { return XCTFail("没带上这一路的字段") }
        XCTAssertEqual(fields["audioType"], .string("media"))

        sound.speak(1)
        sound.speak(2)
        sound.speak(3)
        try await rig.assertSound([[102, 1], [102, 2], [102, 3]], "外面解出来的声音")

        try await call.sendFrame()
        try await call.sendFrame()
        let session = rig.session
        try await waitUntil("画面照常") { session.frames.count == 2 }
        XCTAssertTrue(session.frames.firstIsKeyframe && session.frames.isClean)

        XCTAssertEqual(sound.stopCount, 0)
        XCTAssertEqual(timing.stopCount, 0)
        try await rig.finish("带着外面的声音和时钟")
    }

    /// 流号是随机的 64 位数，一半最高位是 1。这一半在线上有两种写法：16 字节的正数、8 字节的负数（那 64 位一样，
    /// 读出来却是两个数）；真手机用哪一种没有实测过。应答里回填的得和发来的是同一种写法——参考实现是把读到的数
    /// 原样放回去的；换了写法，手机读到的就不是它发来的那个流号了。外面的声音通道拿到的是那 64 位。
    func testAStreamNumberWithItsTopBitSetIsEchoedTheWayThePhoneWroteIt() async throws {
        let rig = Rig()
        try await rig.ready()
        let call = try await rig.call()

        // `startAudio` 里核对了：回填的解出来和发去的是同一种数，应答的字节里也找得到发去的那一串。
        let wide: UInt64 = 0xF123_4567_89AB_CDEF
        let asUnsigned = try await rig.startAudio(call, type: 102, audioType: "media", streamID: wide)
        XCTAssertEqual(asUnsigned.request.connectionID, wide, "16 字节的正数：外面拿到的是原值")
        XCTAssertEqual(
            try ScriptedCarPlayPhone.integerBytes(of: .unsigned(wide)),
            Data([0x14] + [UInt8](repeating: 0, count: 8) + [0xF1, 0x23, 0x45, 0x67, 0x89, 0xAB, 0xCD, 0xEF]))

        let negative: UInt64 = 0xE0FE_DCBA_9876_5432
        let asSigned = try await rig.startAudio(
            call, type: 101, audioType: "alert", streamID: negative, writing: .signed)
        XCTAssertEqual(asSigned.request.connectionID, negative, "8 字节的负数：外面拿到的是同样的 64 位")
        XCTAssertEqual(
            try ScriptedCarPlayPhone.integerBytes(of: .integer(Int64(bitPattern: negative))),
            Data([0x13, 0xE0, 0xFE, 0xDC, 0xBA, 0x98, 0x76, 0x54, 0x32]))

        // 最高位是 0 的照旧是最短的写法。
        let small = try await rig.startAudio(call, type: 100, audioType: "default", streamID: 0x1234_5678)
        XCTAssertEqual(small.request.connectionID, 0x1234_5678)

        // 画面那一路的流号这一通也是最高位为 1 的（脚本手机单数的通话都是）：密钥从它派生，解得开就是读对了。
        XCTAssertGreaterThan(ScriptedCarPlayPhone.videoStreamID(forCall: call.number), UInt64(Int64.max))
        try await call.sendFrame()
        let session = rig.session
        try await waitUntil("画面解得开") { session.frames.count == 1 }
        XCTAssertTrue(session.frames.firstIsKeyframe && session.frames.isClean)
        try await rig.finish("流号最高位是 1 的一通")
    }

    /// 同一部手机连着打四通：画面的流号依次是 16 字节的正数、小数、8 字节的负数、小数。每一通的画面都解得开
    /// ——密钥是从流号派生的，哪一种写法读错一位都解不开。
    func testPictureDecryptsWhicheverWayThePhoneWritesItsStreamNumber() async throws {
        let rig = Rig()
        try await rig.ready()
        var seen: [String] = []
        for round in 1...4 {
            let call = try await rig.call()
            let id = ScriptedCarPlayPhone.videoStreamID(forCall: call.number)
            let written = ScriptedCarPlayPhone.videoStreamWriting(forCall: call.number).value(id)
            seen.append("\(try ScriptedCarPlayPhone.integerBytes(of: written).count)")
            try await call.sendFrame()
            let session = rig.session
            try await waitUntil("第 \(round) 通的画面解得开") { session.frames.count == round }
            XCTAssertTrue(session.frames.isClean, "第 \(round) 通")
            await call.hangUp()
            let timing = rig.media.timings[round - 1]
            try await waitUntil("第 \(round) 通收了场") { timing.stopCount == 1 }
        }
        XCTAssertEqual(seen, ["17", "2", "9", "2"], "四通的流号在线上依次是 16 字节的正数、小数、8 字节的负数、小数")
        try await rig.finish("四通、三种写法")
    }

    /// 不给外面的声音和时钟（默认）：对表口答 0，声音那一路给的是接收端自己那个按字节流连接的占位口。
    func testWithoutHooksTheSoundPortIsThePlaceholder() async throws {
        let rig = Rig(hooked: false)
        try await rig.ready()
        let call = try await rig.call()
        XCTAssertEqual(call.receiverTimingPort, 0)
        let ports = try await rig.phone.startAudio(
            call, type: 102, audioType: "media", streamID: 9, formatBits: 0x40_0000)
        XCTAssertEqual(ports?.dataPort, 7300)
        XCTAssertEqual(ports?.controlPort, 0)
        XCTAssertNil(ports?.streamConnectionID, "占位的那一路照旧，不回填流号")
        let nothing = try await rig.phone.feedback(call)
        XCTAssertNil(nothing, "没有外面的声音时 /feedback 答空体")
        XCTAssertEqual(rig.media.audio.count, 0)
        try await rig.finish("没有外面的声音和时钟")
    }

    /// 几路声音穿插着来，每一帧到接收端时都带着它是哪一路——按 SETUP 里那一路的类型号盖的：100 主声音、
    /// 101 另一路、102 高质量的那一路；通道自己标了什么不算。几路的采样率、声道数各不相同，接收端靠这一项把
    /// 它们分开放；不带的话被当成一路接着放，格式对不上的那一路会变调。
    func testEverySoundFrameReachesTheSinkStampedWithTheLaneOfItsStream() async throws {
        let rig = Rig()
        try await rig.ready()
        let call = try await rig.call()
        let prompts = try await rig.startAudio(call, type: 100, audioType: "default", streamID: 1)
        let alerts = try await rig.startAudio(call, type: 101, audioType: "alert", streamID: 2)
        let music = try await rig.startAudio(call, type: 102, audioType: "media", streamID: 3)

        music.speak(1)
        try await rig.assertSound([[102, 1]], "音乐")
        prompts.speak(1, lane: .mainHigh)
        try await rig.assertSound([[102, 1], [100, 1]], "提示音")
        alerts.speak(1, lane: .mainHigh)
        try await rig.assertSound([[102, 1], [100, 1], [101, 1]], "另一路")
        music.speak(2, lane: .alternate)
        try await rig.assertSound([[102, 1], [100, 1], [101, 1], [102, 2]], "又是音乐")
        XCTAssertEqual(
            rig.session.audioLanes, [.mainHigh, .main, .alternate, .mainHigh],
            "每一帧标的是它那一路的类型号对应的那一路，不是通道自己标的")
        try await rig.finish("三路声音穿插着来")
    }

    // MARK: 通道的生死

    /// 两路声音都在出声，手机 TEARDOWN 其中一路：只停点到的那一路，它之后才出的声音不进帧流；另一路照常。
    /// 之后不点名的 TEARDOWN 把剩下的声音也停了，时钟不动（通话还在）；再 SETUP 又是一条新通道。
    func testTearingDownOneSoundStreamStopsOnlyThatOne() async throws {
        let rig = Rig()
        try await rig.ready()
        let call = try await rig.call()
        let timing = try XCTUnwrap(rig.media.timings.first)
        let alerts = try await rig.startAudio(call, type: 101, audioType: "alert", streamID: 1)
        // 这一路不守规矩：被停了还接着出声。
        rig.media.nextAudio(.init(keepsTalkingAfterStop: true))
        let music = try await rig.startAudio(call, type: 102, audioType: "media", streamID: 2)
        alerts.speak(1)
        try await rig.assertSound([[101, 1]], "提示音")
        music.speak(1)
        try await rig.assertSound([[101, 1], [102, 1]], "音乐")

        try await rig.phone.stopStreams(call, types: [102])
        XCTAssertEqual(music.stopCount, 1, "TEARDOWN 的应答回来时，点到的那一路已经停了")
        XCTAssertEqual(alerts.stopCount, 0, "没点到的不动")
        music.speak(2)
        music.speak(3)
        alerts.speak(2)
        try await rig.assertSound([[101, 1], [102, 1], [101, 2]], "停掉的那一路之后出的声音不进帧流")
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(rig.session.audioCount, 3, "停掉的那一路的声音过一会儿也没有冒出来")

        try await rig.phone.stopStreams(call, types: nil)
        XCTAssertEqual(alerts.stopCount, 1, "不点名：全部的声音都停")
        XCTAssertEqual(timing.stopCount, 0, "通话还在，时钟不停")

        let again = try await rig.startAudio(call, type: 102, audioType: "media", streamID: 3)
        XCTAssertEqual(rig.media.audio.count, 3, "再 SETUP 是一条新通道")
        again.speak(9)
        try await rig.assertSound([[101, 1], [102, 1], [101, 2], [102, 9]], "重新起的那一路")
        try await rig.finish("分流 TEARDOWN 之后")
    }

    /// 同一通里同一个流类型再 SETUP 一次（手机换了声音格式）：旧通道停掉、新的顶上；别的类型不动。
    func testSettingUpTheSameSoundStreamAgainReplacesTheChannel() async throws {
        let rig = Rig()
        try await rig.ready()
        let call = try await rig.call()
        let alerts = try await rig.startAudio(call, type: 101, audioType: "alert", streamID: 1)
        rig.media.nextAudio(.init(keepsTalkingAfterStop: true))
        let first = try await rig.startAudio(call, type: 102, streamID: 2, formatBits: 0x40_0000)
        first.speak(1)
        try await rig.assertSound([[102, 1]], "换格式之前")

        let second = try await rig.startAudio(call, type: 102, streamID: 3, formatBits: 0x80_0000)
        XCTAssertEqual(first.stopCount, 1, "新的 SETUP 应答回来时，旧通道已经停了")
        XCTAssertEqual(alerts.stopCount, 0)
        XCTAssertEqual(second.request.formatBits, 0x80_0000)
        // 两条通道各有各的搬运任务，彼此之间不保先后：一包一包来。
        first.speak(2)
        second.speak(7)
        try await rig.assertSound([[102, 1], [102, 7]], "旧通道之后出的声音不进帧流")
        alerts.speak(5)
        try await rig.assertSound([[102, 1], [102, 7], [101, 5]], "别的类型照常")
        try await rig.finish("同一路声音重新 SETUP 之后")
    }

    /// 同一通里手机把第一段 SETUP 又发了一遍：向外面要一条新的时钟通道、把它的口写进应答，原来那条停掉。
    /// 声音通道不受牵连。
    func testSettingUpTheCallAgainReplacesTheTimingChannel() async throws {
        let rig = Rig()
        try await rig.ready()
        let call = try await rig.call()
        let first = try XCTUnwrap(rig.media.timings.first)
        let sound = try await rig.startAudio(call, type: 102)

        let port = try await rig.phone.setUpAgain(call)
        XCTAssertEqual(rig.media.timings.count, 2, "又要了一条时钟通道")
        let second = rig.media.timings[1]
        XCTAssertEqual(port, Int(second.localPort), "应答里是新那条的口")
        XCTAssertEqual(second.request.call, 1, "还是同一通")
        XCTAssertEqual(second.startCount, 1)
        XCTAssertEqual(first.stopCount, 1, "应答回来时，原来那条已经停了")
        XCTAssertEqual(second.stopCount, 0)
        XCTAssertEqual(sound.stopCount, 0, "声音通道不动")

        // `/feedback` 用的是新那条的读数。
        first.setNow(111)
        second.setNow(222)
        let reply = try await rig.phone.feedback(call)
        guard case .dict(let fields)? = reply, case .array(let streams)? = fields["streams"],
            case .dict(let entry)? = streams.first
        else { return XCTFail("/feedback 的应答不对：\(String(describing: reply))") }
        XCTAssertEqual(entry["timestamp"], .integer(222))
        try await rig.finish("第一段 SETUP 发了两遍")
    }

    /// 手机挂断：这一通的声音通道和时钟通道都停掉。再打来的一通各要各的新通道，拿到的是新一通的密钥。
    func testHangingUpStopsEveryChannelAndTheNextCallGetsItsOwn() async throws {
        let rig = Rig()
        try await rig.ready()
        let firstCall = try await rig.call()
        let firstTiming = try XCTUnwrap(rig.media.timings.first)
        let firstSound = try await rig.startAudio(firstCall, type: 102)
        firstSound.speak(1)
        try await rig.assertSound([[102, 1]], "第一通")
        let firstSecret = try XCTUnwrap(firstCall.sharedSecret)

        await firstCall.hangUp()
        try await waitUntil("挂断之后这一通的通道都停了") { firstSound.stopCount == 1 && firstTiming.stopCount == 1 }
        XCTAssertFalse(rig.run.isDone)

        let secondCall = try await rig.call()
        XCTAssertEqual(rig.media.timings.count, 2, "新的一通要了自己的时钟通道")
        let secondTiming = rig.media.timings[1]
        XCTAssertEqual(secondTiming.request.call, 2)
        XCTAssertEqual(secondCall.receiverTimingPort, Int(secondTiming.localPort))
        let secondSound = try await rig.startAudio(secondCall, type: 102)
        XCTAssertEqual(secondSound.request.call, 2)
        XCTAssertEqual(secondSound.request.sharedSecret, secondCall.sharedSecret)
        XCTAssertNotEqual(secondSound.request.sharedSecret, firstSecret, "每一通的密钥不同")
        secondSound.speak(2)
        try await rig.assertSound([[102, 1], [102, 2]], "第二通")
        XCTAssertEqual(firstSound.stopCount, 1, "上一通的通道没有被再停一遍")
        try await rig.finish("挂断再打来之后")
    }

    /// 第一通没挂又来一通：新的一通验证通过的那一刻，上一通的声音和时钟就停了——不等上一通的控制连接自己断。
    /// 上一通随后才挂断，不动新一通的通道。
    func testASecondCallTakingOverStopsTheFirstCallsChannels() async throws {
        let rig = Rig()
        try await rig.ready()
        let firstCall = try await rig.call()
        let firstTiming = try XCTUnwrap(rig.media.timings.first)
        rig.media.nextAudio(.init(keepsTalkingAfterStop: true))
        let firstSound = try await rig.startAudio(firstCall, type: 102)

        let other = Rig.makePhone(rig.world, rig.identities)
        let secondCall = try await other.call(width: Self.width, height: Self.height)
        XCTAssertEqual(firstSound.stopCount, 1, "新的一通接通时，上一通的声音已经停了")
        XCTAssertEqual(firstTiming.stopCount, 1)
        let secondTiming = rig.media.timings[1]
        let before = rig.media.audio.count
        _ = try await other.startAudio(secondCall, type: 102, audioType: "media", streamID: 5, formatBits: 0)
        XCTAssertEqual(rig.media.audio.count, before + 1)
        let secondSound = rig.media.audio[before]
        try await waitUntil("第二通的声音通道起来") { secondSound.startCount == 1 }

        // 上一通这才挂断（它的连接其实已经被接收端关了）：新一通的通道不受牵连。
        await firstCall.hangUp()
        firstSound.speak(1)
        secondSound.speak(2)
        try await rig.assertSound([[102, 2]], "只有新一通的声音")
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(rig.session.audioCount, 1)
        XCTAssertEqual(secondSound.stopCount, 0)
        XCTAssertEqual(secondTiming.stopCount, 0)
        try await rig.finish("两通重叠之后")
        await other.shutdown()
    }

    /// 喊停时有一条声音通道还卡在「起来」那一步：喊停照样限时返回，通道被停掉，什么都不剩。
    func testStopWhileASoundChannelIsStillStarting() async throws {
        let rig = Rig()
        try await rig.ready()
        let call = try await rig.call()
        rig.media.nextAudio(.init(startHangsUntilStopped: true))
        let stuck = try await rig.startAudio(call, type: 102)
        let fine = try await rig.startAudio(call, type: 101, audioType: "alert", streamID: 4)
        fine.speak(1)
        try await rig.assertSound([[101, 1]], "另一路照常")
        try await rig.finish("一条声音通道卡在起来那一步时喊停")
        XCTAssertEqual(stuck.stopCount, 1)
        XCTAssertEqual(fine.stopCount, 1)
    }

    /// 两处同时喊停（编排器被取消时自己会停内容源，上层随后又停一遍）：后到的那一个等先到的走完才返回。
    /// 这里让先到的那一次卡在「停声音通道」上，后到的不能先回去——它一回去，调用的人就当什么都不剩了。
    func testASecondStopWaitsForTheOneInProgress() async throws {
        let rig = Rig()
        try await rig.ready()
        let call = try await rig.call()
        rig.media.nextAudio(.init(stopHangsUntilAllowed: true))
        let sound = try await rig.startAudio(call, type: 102)

        let source = rig.source
        let first = Outcome { await source.stop() }
        try await waitUntil("先到的那一次喊停走到了「停声音通道」") { sound.stopCount == 1 }
        let second = Outcome { await source.stop() }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(first.isDone, "先到的还卡着")
        XCTAssertFalse(second.isDone, "后到的不能先返回：先到的还没走完")

        sound.letStopReturn()
        try await waitUntil("两次喊停都返回了") { first.isDone && second.isDone }
        let census = rig.world.faults.census
        XCTAssertEqual(census.listeners, 0, "返回时监听口都关了")
        XCTAssertEqual(census.unclosedLinks, 0, "返回时每条连接都关过了")

        // 之后再喊停一次：没有东西可停，当场返回。
        await source.stop()
        rig.run.cancel()
        let run = rig.run
        try await waitUntil("编排器收尾") { run.isDone }
        await rig.phone.shutdown()
        await rig.world.assertNothingLeftBehind("同时喊停两次之后")
    }

    // MARK: /feedback

    /// 手机来问 `/feedback`：没有声音时答空体；有声音时每路活着的通道各报一项，时间取时钟通道此刻的读数；
    /// 通道说不报的不列；停掉的不再问。
    func testFeedbackCarriesWhatTheChannelsReport() async throws {
        let rig = Rig()
        try await rig.ready()
        let call = try await rig.call()
        let timing = try XCTUnwrap(rig.media.timings.first)
        let empty = try await rig.phone.feedback(call)
        XCTAssertNil(empty, "还没有声音：答空体")

        let alerts = try await rig.startAudio(call, type: 101, audioType: "alert", streamID: 1)
        let music = try await rig.startAudio(call, type: 102, audioType: "media", streamID: 2)
        rig.media.nextAudio(.init(reportsNoFeedback: true))
        let silent = try await rig.startAudio(call, type: 100, audioType: "default", streamID: 3)

        timing.setNow(0x1234_5678_0000_0001)
        let reply = try await rig.phone.feedback(call)
        XCTAssertEqual(
            reply,
            .dict([
                "streams": .array([
                    .dict(["type": .integer(101), "timestamp": .integer(0x1234_5678_0000_0001)]),
                    .dict(["type": .integer(102), "timestamp": .integer(0x1234_5678_0000_0001)]),
                ])
            ]), "每路各一项，按 SETUP 的先后；说不报的那一路不列")
        XCTAssertEqual(silent.feedbackAskedAt.last, 0x1234_5678_0000_0001, "不报的那一路也问过")

        // 时钟往前走了，再问一次拿到的是新的读数。真的 NTP 读数最高位是 1（1900 年起的秒数早过了 2^31）：
        // 通道报的是一个放不进有符号 64 位的无符号数，到手机那里还是那个数（线上是 16 字节的写法）。
        timing.setNow(0xECD1_2345_0000_0002)
        let later = try await rig.phone.feedback(call)
        guard case .dict(let fields)? = later, case .array(let streams)? = fields["streams"],
            case .dict(let first)? = streams.first
        else { return XCTFail("第二次 /feedback 的应答不对：\(String(describing: later))") }
        XCTAssertEqual(first["timestamp"], .unsigned(0xECD1_2345_0000_0002))

        // 只剩说不报的那一路：没有哪一项可列，答空体（不是一个空的 streams）。
        try await rig.phone.stopStreams(call, types: [101, 102])
        let askedBefore = (
            alerts.feedbackAskedAt.count, music.feedbackAskedAt.count, silent.feedbackAskedAt.count
        )
        let onlySilent = try await rig.phone.feedback(call)
        XCTAssertNil(onlySilent, "没有一路要报：答空体")
        XCTAssertEqual(alerts.feedbackAskedAt.count, askedBefore.0, "停掉的通道不再问")
        XCTAssertEqual(music.feedbackAskedAt.count, askedBefore.1)
        XCTAssertEqual(silent.feedbackAskedAt.count, askedBefore.2 + 1, "还活着的那一路照问")

        try await rig.phone.stopStreams(call, types: [100])
        let afterTeardown = try await rig.phone.feedback(call)
        XCTAssertNil(afterTeardown, "声音都停了：答空体")
        try await rig.finish("问过几次 /feedback 之后")
    }

    // MARK: 外面接不下来

    /// 外面的口绑不上（工厂抛错）：时钟答 0，那一路声音不写进应答，各记一笔；通话不断，画面和别的声音照常。
    func testWhenOutsideCannotOpenItsPortsTheCallGoesOn() async throws {
        let rig = Rig()
        rig.media.failTiming()
        rig.media.failAudio(types: [102])
        try await rig.ready()
        let call = try await rig.call()
        XCTAssertEqual(call.receiverTimingPort, 0, "时钟接不下来：答 0")
        XCTAssertEqual(rig.media.timings.count, 0)

        let refused = try await rig.phone.startAudio(
            call, type: 102, audioType: "media", streamID: 2, formatBits: 0)
        XCTAssertNil(refused, "接不下来的那一路不写进应答")
        let alerts = try await rig.startAudio(call, type: 101, audioType: "alert", streamID: 1)
        alerts.speak(1)
        try await rig.assertSound([[101, 1]], "别的声音照常")
        try await call.sendFrame()
        let session = rig.session
        try await waitUntil("画面照常") { session.frames.count == 1 }
        XCTAssertFalse(rig.run.isDone)

        let noted = rig.world.notes.notes(about: "carplay.receiver.media")
        XCTAssertEqual(noted.map { $0["what"] ?? "?" }, ["timing", "audio"])
        XCTAssertEqual(noted.last?["type"], "102")
        XCTAssertEqual(noted.first?["call"], "1")
        // 出错只记类别（错误域#错误码），不记描述：外面的错误里带着什么这一层说不准。
        for note in noted {
            let error = note["error"] ?? ""
            XCTAssertTrue(error.hasSuffix("#1") && !error.contains("WHY-IT-COULD-NOT-BIND"), "\(note)")
        }
        try await rig.finish("外面接不下来")
    }
}
