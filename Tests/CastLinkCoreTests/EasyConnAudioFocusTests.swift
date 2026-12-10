import CastLinkCore
import CastLinkPorts
import EasyConnProtocol
import EasyConnSink
import Foundation
import Simulation
import XCTest

/// 车机一侧声音焦点变化时亿连宿的处理。虚拟车机照真接收端实测的规矩处理到来的声音数据
/// （短暂失去：丢掉，焦点回来自己恢复；永久失去：丢掉，直到收到新的 AudioStart），
/// 所以这里看的是车机那头的结果：哪些数据真的被播了、哪些被丢了、收到过几次 AudioStart。
final class EasyConnAudioFocusTests: XCTestCase {
    /// 把会话报出来的声音情况按先后记下来。
    private final class OutputLog: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [SinkAudioOutput] = []
        private var ended = false

        init(_ session: any SinkSession) {
            let changes = session.audioOutputChanges
            Task {
                for await value in changes { self.lock.withLock { self.values.append(value) } }
                self.lock.withLock { self.ended = true }
            }
        }

        var seen: [SinkAudioOutput] { lock.withLock { values } }
        var hasEnded: Bool { lock.withLock { ended } }

        func wait(for expected: [SinkAudioOutput], _ what: String) async throws {
            try await waitUntil(what, timeoutSeconds: 10) { self.seen == expected }
        }

        /// 会话收尾、这条流到头之后读到的全部取值。「除了这几个没有报过别的」只有这时才说得出：流是后台
        /// 任务在读的，车机播到第几包和它读到第几个值没有先后——挤着跑时碰到过两包都播了、它一个还没读。
        func whole(afterEnding session: any SinkSession) async throws -> [SinkAudioOutput] {
            await session.teardown()
            try await waitUntil("声音情况的流到头", timeoutSeconds: 10) { self.hasEnded }
            return seen
        }
    }

    private struct Rig {
        let clock = VirtualClock()
        let car: VirtualEasyConnCar
        let env: RuntimeEnv
        // 起播前垫的那段静音关掉：这里按包数核车机收到的声音。
        let sink = EasyConnReverseSink(audioCushion: nil)
        let peer = DiscoveredPeer(id: "car:10930", name: "亿连车机", sinkID: SinkID("easyconn.reverse"))

        init() {
            // 视频帧从不供给：车机一直在拉帧，会话一直活着。
            car = VirtualEasyConnCar(pullCount: 1, reconnectable: true)
            env = RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: InMemoryFabric())
            car.start(env: env)
        }

        func connect() async throws -> any SinkSession {
            let (sink, peer, env) = (self.sink, self.peer, self.env)
            return try await withTimeout("连上虚拟车机", seconds: 10) {
                try await sink.connect(to: peer, env: env)
            }
        }

        /// 送一包声音（载荷的第一个字节就是它的编号）。
        func play(_ index: UInt8, on session: any SinkSession) async throws {
            let frame = AudioFrame(
                encoding: .pcm, payload: Data([index, 0, 0, 0]), ptsNanos: 0, sampleRate: 48000, channels: 2)
            try await session.send(.audio(frame))
        }

        /// 车机一侧的声音焦点变了。返回时手机已经应答、也已经按新状态处理（等不到应答算失败，不挂住）。
        func focus(_ change: EasyConnCarStatus.AudioFocusChange) async throws {
            let car = self.car
            try await withTimeout("手机应答车机的声音焦点通知", seconds: 10) {
                await car.changeAudioFocus(change)
            }
        }

        func played(_ count: Int, _ what: String) async throws {
            let car = self.car
            try await waitUntil(what, timeoutSeconds: 10) { await car.recorder.audioCount() == count }
        }

        /// 车机真正播出来的那些包的编号，按先后。
        func playedIndices() async -> [UInt8] {
            await car.recorder.frames.compactMap { frame in
                if case .audio(let audio) = frame { return audio.payload.first }
                return nil
            }
        }
    }

    /// 永久失去焦点（车机切到收音机）：这期间的声音数据不发，上层得到「被占用」。车机不会主动还回来
    /// （实测），要上层触发恢复（`resumeAudio()`）：那之后先重新发一次 AudioStart 再接着发数据，车机重新出声，画面不受影响。
    /// 改之前：数据一直白发，车机一直静音，直到重连。
    func testAfterAPermanentLossSoundComesBackWhenTheUserAsksForIt() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        let log = OutputLog(session)
        for index in UInt8(0)...2 { try await rig.play(index, on: session) }
        try await rig.played(3, "失去焦点之前的三包都播了")
        try await log.wait(for: [.idle, .playing], "第一包之前声明了声音")

        try await rig.focus(.lostPermanently)
        try await log.wait(for: [.idle, .playing, .displaced], "上层得知声音被车机别的音源占用")
        for index in UInt8(3)...5 { try await rig.play(index, on: session) }
        try await rig.focus(.lostPermanently)  // 车机又报了一次同样的事：状态没变，不再报

        await session.resumeAudio()
        try await log.wait(
            for: [.idle, .playing, .displaced, .idle], "要求恢复之后、下一包到来之前，还没有重新声明")
        try await rig.play(6, on: session)
        try await rig.played(4, "恢复之后的那一包播了")
        try await log.wait(for: [.idle, .playing, .displaced, .idle, .playing], "重新声明了")

        let indices = await rig.playedIndices()
        let starts = await rig.car.mirror.audioStarts
        let discarded = await rig.car.mirror.audioPacketsDiscarded
        XCTAssertEqual(indices, [0, 1, 2, 6])
        XCTAssertEqual(starts, 2, "恢复时重新声明了一次")
        XCTAssertEqual(discarded, 0, "被占用期间的三包没有发到车机去白白丢掉")
        await session.teardown()
        try await waitUntil("会话收尾后，声音情况的流结束", timeoutSeconds: 10) { log.hasEnded }
    }

    /// 接收端自己报焦点回来（实测过的部分车机在永久失去之后从不这样报，别的接收端也许会）：同样恢复。
    func testAfterAPermanentLossSoundAlsoComesBackIfTheCarReportsTheFocusAgain() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        let log = OutputLog(session)
        try await rig.play(0, on: session)
        try await rig.played(1, "失去焦点之前的一包播了")

        try await rig.focus(.lostPermanently)
        try await rig.play(1, on: session)
        try await rig.focus(.gained)
        try await rig.play(2, on: session)
        try await rig.played(2, "焦点回来之后的那一包播了")
        try await log.wait(for: [.idle, .playing, .displaced, .idle, .playing], "被占用、还回来、重新声明")

        let indices = await rig.playedIndices()
        let starts = await rig.car.mirror.audioStarts
        XCTAssertEqual(indices, [0, 2])
        XCTAssertEqual(starts, 2)
        await session.teardown()
    }

    /// 声音没有被占用时要求「恢复」：什么都不做——不重新声明（那会让车机白白重建一次播放器），也不报变化。
    func testAskingToResumeWhenNothingWasTakenAwayDoesNothing() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        let log = OutputLog(session)
        await session.resumeAudio()  // 还没出过声
        try await rig.play(0, on: session)
        try await rig.played(1, "第一包播了")
        await session.resumeAudio()  // 正在出声
        try await rig.play(1, on: session)
        try await rig.played(2, "第二包照常播了")

        let starts = await rig.car.mirror.audioStarts
        XCTAssertEqual(starts, 1, "全程只声明过一次")
        let whole = try await log.whole(afterEnding: session)
        XCTAssertEqual(whole, [.idle, .playing], "订阅时的当前状态之后，只报过一次：开始出声")
    }

    // MARK: - 上层要求先不出声（用户关了「传声音」，或这条会话一开始就不该出声）

    /// 出声中被要求停：对车机发 AudioStop（让它停掉播放器、放掉声音焦点），之后的声音帧不发；
    /// 再要求恢复：重新声明、接着出声。画面这条路不参与。
    func testPausingTellsTheCarToStopAndNothingMoreIsSentUntilResumed() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        let log = OutputLog(session)
        for index in UInt8(0)...1 { try await rig.play(index, on: session) }
        try await rig.played(2, "停之前的两包都播了")

        await session.pauseAudio()
        let car = rig.car
        try await waitUntil("车机收到 AudioStop", timeoutSeconds: 10) { await car.mirror.audioStops == 1 }
        for index in UInt8(2)...3 { try await rig.play(index, on: session) }

        await session.resumeAudio()
        try await rig.play(4, on: session)
        try await rig.played(3, "恢复之后的那一包播了")
        try await log.wait(for: [.idle, .playing, .idle, .playing], "出声、停、恢复后重新出声")

        let indices = await rig.playedIndices()
        let (starts, stops, discarded) = await (
            car.mirror.audioStarts, car.mirror.audioStops, car.mirror.audioPacketsDiscarded
        )
        XCTAssertEqual(indices, [0, 1, 4])
        XCTAssertEqual(starts, 2, "恢复时重新声明了一次")
        XCTAssertEqual(stops, 1)
        XCTAssertEqual(discarded, 0, "停着的时候没有再往车机发声音数据")
        await session.teardown()
    }

    /// 会话一建好就被要求先不出声（上一条会话里声音被车机别的音源占用了，自动重连后不该抢回来）：
    /// 源照常送声音，这条会话一次都不声明，车机那头正在放的东西不会被打断。之后上层触发恢复（`resumeAudio()`）才出声。
    func testASessionPausedBeforeItsFirstFrameNeverDeclaresSoundUntilResumed() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        await session.pauseAudio()
        for index in UInt8(0)...1 { try await rig.play(index, on: session) }

        await session.resumeAudio()
        try await rig.play(2, on: session)
        try await rig.played(1, "恢复之后的那一包播了")

        let indices = await rig.playedIndices()
        let car = rig.car
        let (starts, stops, discarded) = await (
            car.mirror.audioStarts, car.mirror.audioStops, car.mirror.audioPacketsDiscarded
        )
        XCTAssertEqual(indices, [2], "恢复之前的两包没有发出去")
        XCTAssertEqual(starts, 1, "只在恢复之后声明过一次")
        XCTAssertEqual(stops, 0, "没声明过就没有东西要停")
        XCTAssertEqual(discarded, 0)
        await session.teardown()
    }

    /// 声音已经被车机别的音源占用时再被要求停：车机的播放器本来就停着，不用发 AudioStop；
    /// 状态从「被占用」变成「没在送」。之后要求恢复照样管用。
    func testPausingWhileDisplacedSendsNoStopAndResumeStillWorks() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        let log = OutputLog(session)
        try await rig.play(0, on: session)
        try await rig.played(1, "第一包播了")
        try await rig.focus(.lostPermanently)

        await session.pauseAudio()
        try await log.wait(for: [.idle, .playing, .displaced, .idle], "从「被占用」变成「没在送」")
        await session.resumeAudio()
        try await rig.play(1, on: session)
        try await rig.played(2, "恢复之后的那一包播了")

        let (starts, stops) = await (rig.car.mirror.audioStarts, rig.car.mirror.audioStops)
        XCTAssertEqual(starts, 2)
        XCTAssertEqual(stops, 0)
        let whole = try await log.whole(afterEnding: session)
        XCTAssertEqual(whole, [.idle, .playing, .displaced, .idle, .playing])
    }

    /// 上层要求停着的时候，车机那头焦点怎么变都不改变「是上层不要声音」：
    /// 报焦点到手不会因此恢复出声，报永久失去也不改成「被占用」。
    func testWhilePausedTheCarsFocusReportsChangeNothing() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        let log = OutputLog(session)
        try await rig.play(0, on: session)
        try await rig.played(1, "第一包播了")
        await session.pauseAudio()

        try await rig.focus(.lostPermanently)
        try await rig.focus(.gained)
        try await rig.play(1, on: session)
        await session.resumeAudio()
        try await rig.play(2, on: session)
        try await rig.played(2, "恢复之后的那一包播了")

        let indices = await rig.playedIndices()
        XCTAssertEqual(indices, [0, 2], "停着的时候到来的那一包没有发")
        let whole = try await log.whole(afterEnding: session)
        XCTAssertEqual(whole, [.idle, .playing, .idle, .playing], "中间没有报过「被占用」")
    }

    /// 声音情况每读一次是一条独立的订阅：先拿到当前状态，再拿到之后的每一次变化；几处一起看互不影响。
    func testEverySubscriberGetsTheCurrentStateFirstAndThenEveryChange() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        let early = OutputLog(session)
        try await rig.play(0, on: session)
        try await rig.played(1, "第一包播了")
        try await rig.focus(.lostPermanently)
        try await early.wait(for: [.idle, .playing, .displaced], "先来的看到了全过程")

        let late = OutputLog(session)
        try await late.wait(for: [.displaced], "后来的先拿到当前状态")
        await session.resumeAudio()
        try await rig.play(1, on: session)
        try await early.wait(for: [.idle, .playing, .displaced, .idle, .playing], "先来的接着收")
        try await late.wait(for: [.displaced, .idle, .playing], "后来的也各收到一份")

        await session.teardown()
        try await waitUntil("会话收尾，两条订阅都结束", timeoutSeconds: 10) { early.hasEnded && late.hasEnded }
    }

    /// 短暂失去焦点（导航播报、来电）：照常发，车机自己丢掉；焦点回来后车机自己恢复，不需要新的 AudioStart。
    func testATransientLossChangesNothingOnThePhoneSide() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        let log = OutputLog(session)
        for index in UInt8(0)...1 { try await rig.play(index, on: session) }
        try await rig.played(2, "失去焦点之前的两包都播了")

        try await rig.focus(.lostTransiently)
        for index in UInt8(2)...3 { try await rig.play(index, on: session) }
        let car = rig.car
        try await waitUntil("短暂失去期间的两包到了车机、被它丢掉", timeoutSeconds: 10) {
            await car.mirror.audioPacketsDiscarded == 2
        }
        try await rig.focus(.gained)
        try await rig.play(4, on: session)
        try await rig.played(3, "焦点回来之后的那一包播了")

        let indices = await rig.playedIndices()
        let starts = await rig.car.mirror.audioStarts
        XCTAssertEqual(indices, [0, 1, 4])
        XCTAssertEqual(starts, 1, "没有重新声明")
        let whole = try await log.whole(afterEnding: session)
        XCTAssertEqual(whole, [.idle, .playing], "短暂失去不算「被占用」，上层看不到变化")
    }

    /// 被压低音量：车机照常播，手机什么都不改。
    func testBeingDuckedChangesNothing() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        try await rig.play(0, on: session)
        try await rig.played(1, "压低之前的一包播了")

        try await rig.focus(.ducked)
        try await rig.play(1, on: session)
        try await rig.played(2, "压低期间的一包照常播了")
        let starts = await rig.car.mirror.audioStarts
        let discarded = await rig.car.mirror.audioPacketsDiscarded
        XCTAssertEqual(starts, 1)
        XCTAssertEqual(discarded, 0)
        await session.teardown()
    }

    /// 车机的声音焦点通知里还有两个变种取值：4146（短暂获得）、4148（获得、别人压低），
    /// 没有在实际报文里见到过；按「拿到焦点」与 4144 同样处理：正在出声时什么都不改；
    /// 被占用之后收到它们，等于车机说焦点回来了，下一包声音之前重新声明、接着出声。
    func testTheTwoOtherGainValuesAreTreatedLikeTheFocusComingBack() async throws {
        for change in [EasyConnCarStatus.AudioFocusChange.gainedTransiently, .gainedWithDucking] {
            let rig = Rig()
            let session = try await rig.connect()
            let log = OutputLog(session)
            try await rig.play(0, on: session)
            try await rig.played(1, "第一包播了")
            try await rig.focus(change)
            try await rig.play(1, on: session)
            try await rig.played(2, "正在出声的接着出声")
            try await log.wait(for: [.idle, .playing], "\(change)：正在出声时不改")

            try await rig.focus(.lostPermanently)
            try await log.wait(for: [.idle, .playing, .displaced], "被占用")
            try await rig.focus(change)
            try await rig.play(2, on: session)
            try await rig.played(3, "焦点回来之后重新出声")
            let starts = await rig.car.mirror.audioStarts
            XCTAssertEqual(starts, 2, "\(change)：重新声明了声音")
            try await log.wait(for: [.idle, .playing, .displaced, .idle, .playing], "回到出声")
            await session.teardown()
        }
    }

    /// 完全不认识的取值：照常应答，什么都不改——不当成失去焦点，也不当成焦点回来。
    func testAFocusValueNobodyKnowsChangesNothing() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        let log = OutputLog(session)
        try await rig.play(0, on: session)
        try await rig.played(1, "第一包播了")
        let car = rig.car
        func unknown() async throws {
            try await withTimeout("手机应答车机状态通知", seconds: 10) {
                await car.sendCarStatus(Data(#"{"audioFocusChange":4150}"#.utf8))
            }
        }
        try await unknown()
        try await rig.play(1, on: session)
        try await rig.played(2, "正在出声的接着出声")

        try await rig.focus(.lostPermanently)
        try await log.wait(for: [.idle, .playing, .displaced], "被占用")
        try await unknown()
        try await rig.play(2, on: session)
        // 用一条要回包的通知当栅栏：它被应答时，前面那一包声音已经被处理过（发了，或者没发）。
        try await rig.focus(.ducked)
        let starts = await rig.car.mirror.audioStarts
        let indices = await rig.playedIndices()
        XCTAssertEqual(starts, 1, "没有重新声明声音")
        XCTAssertEqual(indices, [0, 1], "被占用期间的那一包没有发")
        XCTAssertEqual(log.seen, [.idle, .playing, .displaced], "仍然是被占用")
        let unsolicited = await rig.car.mirror.unsolicitedC2P
        XCTAssertEqual(unsolicited, [])
        await session.teardown()
    }

    /// 永久失去焦点之后重连：新会话从头来，照常声明、照常出声（上一条会话的「没有焦点」不带过来）。
    func testANewSessionStartsWithSoundEvenIfTheLastOneHadLostTheFocus() async throws {
        let rig = Rig()
        let first = try await rig.connect()
        try await rig.play(0, on: first)
        try await rig.played(1, "第一条会话出声了")
        try await rig.focus(.lostPermanently)
        await first.teardown()
        rig.clock.advance(by: try XCTUnwrap(EasyConnReverseSink.defaultInviteCooldown))

        let second = try await rig.connect()
        try await rig.play(1, on: second)
        try await rig.played(2, "新会话出声了")
        let starts = await rig.car.mirror.audioStarts
        XCTAssertEqual(starts, 2)
        await second.teardown()
    }

    /// 车机状态通知一律应答 `0x10461`（带回序号），不管里面是不是声音焦点：真接收端上抓到的还有蓝牙状态。
    /// 以前回的是「不支持」，车机侧记发送状态失败。
    func testEveryCarStatusNotificationIsAcknowledged() async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
        let config = EasyConnCapture.encode(EasyConnCapture.Config(width: 2016, height: 756))
        let payloads = [
            #"{"bluetooth":4128}"#, #"{"audioFocusChange": 4147}"#, #"{"audioFocusChange": 4144}"#,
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
                        EasyConnFraming.business(
                            EasyConnCarStatus.command, Data(payload.utf8), extra: UInt32(50 + index)))
                    let reply = try? await ch.c2pReader.nextBusiness()
                    let text = reply.map { "0x\(String($0.command, radix: 16)) 序号 \($0.extra)" } ?? "连接断了"
                    log.lock.withLock { log.replies.append(text) }
                }
                log.lock.withLock { log.done = true }
            }
        }
        let sink = EasyConnReverseSink(audioCushion: nil)
        let peer = DiscoveredPeer(id: "car:10930", name: "手写车机", sinkID: sink.id)
        let session = try await sink.connect(to: peer, env: env)
        try await waitUntil("车机发完三条状态通知", timeoutSeconds: 10) { log.lock.withLock { log.done } }
        await session.teardown()
        XCTAssertEqual(
            log.lock.withLock { log.replies }, ["0x10461 序号 50", "0x10461 序号 51", "0x10461 序号 52"])
    }

    /// 没有这回事的宿（协议的默认实现）：声音情况的流一个值都不出、直接结束；要求恢复什么都不做。
    func testASinkWithoutTheNotionReportsNothingAndIgnoresResume() async throws {
        struct PlainSession: SinkSession {
            let negotiated = NegotiatedFormat.hd1080p30
            var inputEvents: AsyncStream<InputEvent> { AsyncStream { $0.finish() } }
            func send(_ frame: MediaFrame) async throws {}
            func teardown() async {}
        }
        let session: any SinkSession = PlainSession()
        let log = OutputLog(session)
        await session.resumeAudio()
        try await waitUntil("流直接结束", timeoutSeconds: 10) { log.hasEnded }
        XCTAssertEqual(log.seen, [])
    }
}
