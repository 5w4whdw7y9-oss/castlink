import CastLinkPorts
import EasyConnProtocol
import EasyConnSink
import Foundation
import Simulation
import XCTest

@testable import CastLinkCore

/// 编排器替一次投屏记着「声音现在该不该往接收端送」。
///
/// 背景（真接收端实测）：车机把声音让给它别的音源（收音机之类）之后，任何一条会话一声明声音，车机就把
/// 正在放的那一方打断——自动重连建起来的新会话也一样。所以「被占用」和「用户关了声音」要跨重连记住。
///
/// 这里用真的亿连宿对虚拟车机。虚拟车机的声音焦点是车机的、跨会话的：别的音源占着声音时来的 AudioStart
/// 记一次「打断」（`mirror.audioFocusSteals`）。时间走虚拟时钟：重连前的退避由用例推过去。
final class SessionCoordinatorAudioTests: XCTestCase {
    /// 逐帧可控的源：用例要它出哪一帧它就出哪一帧。可以反复启动（用户停止再开始投屏）。
    private final class ManualSource: ProjectionSource, @unchecked Sendable {
        let id = SourceID("manual.audio")
        let capabilities = SourceCapabilities(
            codecs: [.h264], maxWidth: 4096, maxHeight: 4096, maxFPS: 60, providesAudio: true)
        private let lock = NSLock()
        private var continuation: AsyncStream<MediaFrame>.Continuation?
        private var starts = 0
        private var holds: [Bool] = []
        private var reclaimListeners: [AsyncStream<Void>.Continuation] = []

        var startCount: Int { lock.withLock { starts } }
        /// 编排器说过的「声音归不归接收端别的音源」，按先后。
        var receiverHolds: [Bool] { lock.withLock { holds } }

        func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
            AsyncStream { made in
                lock.withLock {
                    continuation = made
                    starts += 1
                }
            }
        }

        /// 一包声音；载荷的第一个字节是它的编号。
        func emitAudio(_ index: UInt8) {
            let frame = AudioFrame(
                encoding: .pcm, payload: Data([index, 0, 0, 0]), ptsNanos: 0, sampleRate: 48000, channels: 2)
            _ = lock.withLock { continuation }?.yield(.audio(frame))
        }

        /// 一包响的声音（样本够响，认得出「有声音」）；载荷的第一个字节是它的编号。上面那一种的样本只有
        /// 个位数，算带一点底噪的静音。
        func emitLoud(_ index: UInt8, lane: AudioFrame.Lane = .main) {
            let frame = AudioFrame(
                encoding: .pcm, payload: Data([index, 0x40, 0, 0x40]), ptsNanos: 0, sampleRate: 48000,
                channels: 2, lane: lane)
            _ = lock.withLock { continuation }?.yield(.audio(frame))
        }

        /// 一包全是零的声音（手机暂停的时候交来的就是这种）。
        func emitSilence() {
            let frame = AudioFrame(
                encoding: .pcm, payload: Data(count: 4), ptsNanos: 0, sampleRate: 48000, channels: 2)
            _ = lock.withLock { continuation }?.yield(.audio(frame))
        }

        /// 一帧画面（关键帧）；最后一个字节是它的记号。
        func emitKeyframe(mark: UInt8) {
            let frame = VideoFrame(
                codec: .h264, annexB: Data([0, 0, 0, 1, 0x65, 0x88, mark]), ptsNanos: 0, keyframe: true)
            _ = lock.withLock { continuation }?.yield(.video(frame))
        }

        func inject(_ event: InputEvent) async {}
        func stop() async {}

        func setReceiverHoldsAudio(_ held: Bool) async { lock.withLock { holds.append(held) } }

        func audioReclaims() async -> AsyncStream<Void> {
            AsyncStream { made in lock.withLock { reclaimListeners.append(made) } }
        }

        /// 对端把声音要回去了（用户在它的界面上按了播放）。
        func reclaimAudio() {
            for listener in lock.withLock({ reclaimListeners }) { listener.yield(()) }
        }
    }

    /// 编排器报上来的进度和声音情况。
    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var streaming = 0
        private var interrupted = 0
        private var outputs: [SinkAudioOutput] = []

        func note(_ event: SessionEvent) {
            lock.withLock {
                switch event {
                case .streaming: streaming += 1
                case .interrupted: interrupted += 1
                default: break
                }
            }
        }

        func note(_ output: SinkAudioOutput) { lock.withLock { outputs.append(output) } }

        var streamingCount: Int { lock.withLock { streaming } }
        var interruptedCount: Int { lock.withLock { interrupted } }
        var audio: [SinkAudioOutput] { lock.withLock { outputs } }
    }

    private struct Rig {
        let clock = VirtualClock()
        let notes = RecordingNotes()
        let car: VirtualEasyConnCar
        let env: RuntimeEnv
        // 判活看门狗关掉：它也挂在这个时钟上，开着的话 `pendingCount` 里会多一个与本题无关的定时器。
        // 起播前垫的那段静音关掉：这里按包数核车机收到的声音。
        // 两条会话之间靠「钟上只挂着退避那一个定时器」来认，所以收尾时连接当场关，不留着晚点关（那要挂一个）。
        let sink = EasyConnReverseSink(audioCushion: nil, livenessTimeout: nil, lateCloseLimit: nil)
        let peer = DiscoveredPeer(id: "car:10930", name: "亿连车机", sinkID: SinkID("easyconn.reverse"))
        let source = ManualSource()
        let coordinator = SessionCoordinator()
        let log = Log()

        init() {
            // 车机一直拉帧，直到会话被断掉。
            car = VirtualEasyConnCar(pullCount: 1_000_000, reconnectable: true)
            env = RuntimeEnv(
                clock: clock, random: DeterministicRandom(), fabric: InMemoryFabric(), notes: notes)
            car.start(env: env)
        }

        /// 记录里「声音自己回来了」那一笔，写成「名字=值」用空格连起来。
        func returned() -> [String] {
            notes.notes(about: "session.audio.returned").map { note in
                note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
            }
        }

        /// 开始一次投屏。返回的任务就是这次投屏：取消它等于用户点了停止。
        func cast(audioPaused: Bool = false, audioDisplaced: Bool = false) -> Task<Void, any Error> {
            let (coordinator, source, sink, peer, env, log) = (coordinator, source, sink, peer, env, log)
            return Task {
                try await coordinator.run(
                    source: source, sink: sink, peer: peer, env: env,
                    onEvent: { log.note($0) }, audioPaused: audioPaused, audioDisplaced: audioDisplaced,
                    onAudioOutput: { log.note($0) })
            }
        }

        func sourceWasTold(_ expected: [Bool], _ what: String) async throws {
            let source = self.source
            try await waitUntil("\(what)（实际 \(source.receiverHolds)）", timeoutSeconds: 10) {
                source.receiverHolds == expected
            }
        }

        func streaming(_ count: Int, _ what: String) async throws {
            let (log, source) = (log, source)
            try await waitUntil(what, timeoutSeconds: 10) {
                log.streamingCount == count && source.startCount > 0
            }
        }

        func audioLog(_ expected: [SinkAudioOutput], _ what: String) async throws {
            let log = self.log
            try await waitUntil("\(what)（实际 \(log.audio)）", timeoutSeconds: 10) { log.audio == expected }
        }

        func played(_ count: Int, _ what: String) async throws {
            let car = self.car
            try await waitUntil(what, timeoutSeconds: 10) { await car.recorder.audioCount() == count }
        }

        /// 送一帧带记号的画面并等车机收下它：源的帧是按序送进会话的，所以在它之前出的声音帧这时都已经被
        /// 会话处理过（发了，或者丢了）。记号每次要不一样——重连后宿会先补发上一条会话的最后一个关键帧，
        /// 那一帧带的是旧记号，不能把它当成这一帧。
        func pictureArrives(mark: UInt8, _ what: String) async throws {
            source.emitKeyframe(mark: mark)
            let car = self.car
            try await waitUntil(what, timeoutSeconds: 10) {
                await car.recorder.frames.contains { frame in
                    if case .video(let video) = frame { return video.annexB.last == mark }
                    return false
                }
            }
        }

        func focus(_ change: EasyConnCarStatus.AudioFocusChange) async throws {
            let car = self.car
            try await withTimeout("手机应答车机的声音焦点通知", seconds: 10) { await car.changeAudioFocus(change) }
        }

        /// 车机那头把会话断掉，等编排器进入重连前的退避。这时正处在两条会话之间。
        func dropAndWaitForBackoff() async throws {
            let before = log.interruptedCount
            await car.dropSession()
            let (log, clock) = (log, clock)
            try await waitUntil("编排器发现掉线，开始退避", timeoutSeconds: 10) {
                log.interruptedCount == before + 1 && clock.pendingCount == 1
            }
        }

        /// 把退避推过去，等新会话开始出帧。
        func reconnect(streaming total: Int) async throws {
            clock.advance(by: .milliseconds(200))
            try await streaming(total, "自动重连上，重新出帧")
        }

        /// 车机真正播出来的那些声音包的编号，按先后。
        func playedIndices() async -> [UInt8] {
            await car.recorder.frames.compactMap { frame in
                if case .audio(let audio) = frame { return audio.payload.first }
                return nil
            }
        }

        func stop(_ casting: Task<Void, any Error>) async throws {
            casting.cancel()
            _ = try await withTimeout("停止投屏", seconds: 10) { await casting.result }
        }
    }

    // MARK: - 没有被占用、也没有关

    /// 对照：声音好好的时候掉线、自动重连，新会话照常声明声音、接着出声。两条会话之间往上报「没在送」。
    func testAnOrdinaryReconnectCarriesOnWithSound() async throws {
        let rig = Rig()
        let casting = rig.cast()
        try await rig.streaming(1, "开始出帧")
        rig.source.emitAudio(0)
        try await rig.played(1, "掉线之前的一包播了")
        try await rig.audioLog([.idle, .playing], "掉线之前上层得知正在出声")

        try await rig.dropAndWaitForBackoff()
        XCTAssertEqual(rig.log.audio, [.idle, .playing, .idle], "两条会话之间：没在送")
        try await rig.reconnect(streaming: 2)
        rig.source.emitAudio(1)
        try await rig.played(2, "重连后接着出声")
        try await rig.audioLog([.idle, .playing, .idle, .playing], "重连后重新出声")
        let (starts, steals) = await (rig.car.mirror.audioStarts, rig.car.mirror.audioFocusSteals)
        XCTAssertEqual(starts, 2, "新会话重新声明了声音")
        XCTAssertEqual(steals, 0, "车机没有别的音源在放，没有谁被打断")
        try await rig.stop(casting)
    }

    // MARK: - 声音被车机别的音源占用

    /// 车机切到收音机之后掉线、自动重连：新会话不声明声音，收音机不被打断，往上报的仍是「被占用」。
    /// 编排器收到恢复触发（`resumeAudio()`）才重新出声。
    /// 改之前：重连后的新会话一有声音帧就发 AudioStart，把车机正在放的东西打断。
    func testAfterTheCarTookTheSoundAwayAReconnectDoesNotTakeItBack() async throws {
        let rig = Rig()
        let casting = rig.cast()
        try await rig.streaming(1, "开始出帧")
        for index in UInt8(0)...1 { rig.source.emitAudio(index) }
        try await rig.played(2, "被占用之前的两包都播了")
        try await rig.focus(.lostPermanently)
        try await rig.audioLog([.idle, .playing, .displaced], "上层得知声音被车机别的音源占用")

        try await rig.dropAndWaitForBackoff()
        try await rig.reconnect(streaming: 2)
        for index in UInt8(2)...3 { rig.source.emitAudio(index) }
        try await rig.pictureArrives(mark: 1, "新会话的画面到了车机")

        var (starts, steals) = await (rig.car.mirror.audioStarts, rig.car.mirror.audioFocusSteals)
        XCTAssertEqual(starts, 1, "重连后的新会话没有声明声音")
        XCTAssertEqual(steals, 0, "车机正在放的东西没有被打断")
        XCTAssertEqual(rig.log.audio, [.idle, .playing, .displaced], "掉线、重连前后，往上报的一直是「被占用」")

        await rig.coordinator.resumeAudio()
        rig.source.emitAudio(4)
        try await rig.played(3, "触发恢复之后的那一包播了")
        try await rig.audioLog([.idle, .playing, .displaced, .idle, .playing], "恢复后重新出声")
        (starts, steals) = await (rig.car.mirror.audioStarts, rig.car.mirror.audioFocusSteals)
        let indices = await rig.playedIndices()
        XCTAssertEqual(indices, [0, 1, 4], "被占用期间的两包没有发出去")
        XCTAssertEqual(starts, 2)
        XCTAssertEqual(steals, 1, "编排器触发恢复：这一下把声音从车机别的音源那里拿了回来")
        try await rig.stop(casting)
    }

    /// 触发 `resumeAudio()` 的那一刻正好掉线（两条会话之间）：意愿已切回出声，重连上的新会话照常出声。
    func testAskingForTheSoundBackWhileReconnectingStillCounts() async throws {
        let rig = Rig()
        let casting = rig.cast()
        try await rig.streaming(1, "开始出帧")
        rig.source.emitAudio(0)
        try await rig.played(1, "被占用之前的一包播了")
        try await rig.focus(.lostPermanently)
        try await rig.audioLog([.idle, .playing, .displaced], "上层得知声音被占用")

        try await rig.dropAndWaitForBackoff()
        await rig.coordinator.resumeAudio()
        try await rig.reconnect(streaming: 2)
        rig.source.emitAudio(1)
        try await rig.played(2, "重连后的新会话出声了")
        try await rig.audioLog([.idle, .playing, .displaced, .idle, .playing], "两条会话之间要求的恢复算数")
        let starts = await rig.car.mirror.audioStarts
        XCTAssertEqual(starts, 2)
        try await rig.stop(casting)
    }

    /// 车机在发生「被占用」的那条会话里自己说声音还回来了：不再算被占用，之后重连上的新会话照常出声。
    /// （实测过的部分车机从不这样说；别的接收端也许会。）
    func testIfTheCarGivesTheSoundBackItIsNoLongerRemembered() async throws {
        let rig = Rig()
        let casting = rig.cast()
        try await rig.streaming(1, "开始出帧")
        rig.source.emitAudio(0)
        try await rig.played(1, "被占用之前的一包播了")
        try await rig.focus(.lostPermanently)
        try await rig.focus(.gained)
        try await rig.audioLog([.idle, .playing, .displaced, .idle], "车机说还回来了")
        XCTAssertEqual(rig.returned(), ["by=receiver"], "车机自己把声音还回来时记一笔 by=receiver")

        try await rig.dropAndWaitForBackoff()
        try await rig.reconnect(streaming: 2)
        rig.source.emitAudio(1)
        try await rig.played(2, "重连后的新会话出声了")
        let (starts, steals) = await (rig.car.mirror.audioStarts, rig.car.mirror.audioFocusSteals)
        XCTAssertEqual(starts, 2)
        XCTAssertEqual(steals, 0, "车机自己还回来的，没有谁被打断")
        try await rig.stop(casting)
    }

    /// 用户停止再开始投屏是新的一次：上一次投屏里「被占用」的记忆不带过来，照常声明声音。
    /// （这时把车机的声音拿走是用户开始投屏这个动作的预期结果；不想要的人关掉「传声音」。）
    func testStoppingAndCastingAgainStartsAfreshWithSound() async throws {
        let rig = Rig()
        let first = rig.cast()
        try await rig.streaming(1, "第一次投屏开始出帧")
        rig.source.emitAudio(0)
        try await rig.played(1, "被占用之前的一包播了")
        try await rig.focus(.lostPermanently)
        try await rig.audioLog([.idle, .playing, .displaced], "上层得知声音被占用")
        try await rig.stop(first)
        // 同一台车机刚停掉：亿连宿要留 200ms 冷却才再发邀请。
        rig.clock.advance(by: .milliseconds(200))

        let second = rig.cast()
        try await rig.streaming(2, "第二次投屏开始出帧")
        rig.source.emitAudio(1)
        try await rig.played(2, "第二次投屏照常出声")
        let starts = await rig.car.mirror.audioStarts
        XCTAssertEqual(starts, 2)
        try await rig.audioLog(
            [.idle, .playing, .displaced, .idle, .playing], "新的一次从「没在送」开始，然后出声")
        try await rig.stop(second)
    }

    // MARK: - 被占用的时候告诉内容源；内容源说对端把声音要回去了，就恢复
    //
    // 车机别的应用放过声音再停，投屏的声音回不来（车机不说「还回来」，我们一重新声明又会把正在放的
    // 打断，不能主动抢回）。现在的做法：被占的那一刻告诉内容源——车载界面的源在
    // 协议那一头把主声音从手机拿走，手机自己暂停；用户在车载界面上按播放，手机来要主声音，内容源报上来，
    // 编排器这才调用 `resumeAudio()` 恢复。这里用的源只记编排器对它说了什么、由用例替它报「要回去了」。

    /// 车机把声音切走：内容源被告知。内容源说对端把声音要回去了：恢复出声（这一下把车机别的音源打断，是
    /// 用户按播放要的），内容源被告知声音不再归接收端。被占期间的声音不发。
    func testWhenTheCarTakesTheSoundTheSourceIsToldAndItsReclaimBringsTheSoundBack() async throws {
        let rig = Rig()
        let casting = rig.cast()
        try await rig.streaming(1, "开始出帧")
        rig.source.emitAudio(0)
        try await rig.played(1, "被占用之前的一包播了")
        XCTAssertEqual(rig.source.receiverHolds, [], "声音好好的时候没有什么要告诉内容源")
        try await rig.focus(.lostPermanently)
        try await rig.audioLog([.idle, .playing, .displaced], "上层得知声音被占用")
        try await rig.sourceWasTold([true], "内容源被告知声音归接收端别的音源了")
        rig.source.emitAudio(1)
        try await rig.pictureArrives(mark: 1, "被占期间的画面照常到车机")

        rig.source.reclaimAudio()
        try await rig.audioLog([.idle, .playing, .displaced, .idle], "内容源说要回去了：不再是被占用")
        try await rig.sourceWasTold([true, false], "内容源被告知声音不再归接收端别的音源")
        rig.source.emitAudio(2)
        try await rig.played(2, "要回去之后的那一包播了")
        let (starts, steals) = await (rig.car.mirror.audioStarts, rig.car.mirror.audioFocusSteals)
        let indices = await rig.playedIndices()
        XCTAssertEqual(indices, [0, 2], "被占期间的那一包没有发出去")
        XCTAssertEqual(starts, 2, "重新声明了声音")
        XCTAssertEqual(steals, 1, "用户按了播放：这一下把声音从车机别的音源那里拿了回来")
        try await rig.stop(casting)
    }

    /// 声音没被占的时候内容源说「要回去了」（它那头的事，和接收端无关）：什么都不做，也不对内容源说什么。
    func testAReclaimWhileTheSoundIsNotDisplacedChangesNothing() async throws {
        let rig = Rig()
        let casting = rig.cast()
        try await rig.streaming(1, "开始出帧")
        rig.source.emitAudio(0)
        try await rig.played(1, "出着声")
        rig.source.reclaimAudio()
        rig.source.emitAudio(1)
        try await rig.played(2, "照常出声")
        let starts = await rig.car.mirror.audioStarts
        XCTAssertEqual(starts, 1, "没有重新声明")
        XCTAssertEqual(rig.log.audio, [.idle, .playing])
        XCTAssertEqual(rig.source.receiverHolds, [])
        try await rig.stop(casting)
    }

    /// 用户关着「传声音」的时候内容源说「要回去了」：那是不要声音，不因此出声。
    func testAReclaimWhileTheSoundIsTurnedOffDoesNotTurnItOn() async throws {
        let rig = Rig()
        let casting = rig.cast(audioPaused: true)
        try await rig.streaming(1, "开始出帧")
        rig.source.reclaimAudio()
        rig.source.emitAudio(0)
        try await rig.pictureArrives(mark: 1, "画面到了车机")
        let starts = await rig.car.mirror.audioStarts
        XCTAssertEqual(starts, 0, "没有声明声音")
        XCTAssertEqual(rig.log.audio, [.idle])
        XCTAssertEqual(rig.source.receiverHolds, [])
        try await rig.stop(casting)
    }

    /// 被占着的时候掉线、自动重连，新会话被按着不出声；之后内容源说要回去了，新会话照样恢复。
    /// 掉线、重连不重复告诉内容源（它那头的事没有变）。
    func testAfterAReconnectTheSourcesReclaimStillBringsTheSoundBack() async throws {
        let rig = Rig()
        let casting = rig.cast()
        try await rig.streaming(1, "开始出帧")
        rig.source.emitAudio(0)
        try await rig.played(1, "被占用之前的一包播了")
        try await rig.focus(.lostPermanently)
        try await rig.sourceWasTold([true], "内容源被告知")
        try await rig.dropAndWaitForBackoff()
        try await rig.reconnect(streaming: 2)
        rig.source.emitAudio(1)
        try await rig.pictureArrives(mark: 1, "新会话的画面到了车机")
        var starts = await rig.car.mirror.audioStarts
        XCTAssertEqual(starts, 1, "重连后的新会话没有声明声音")
        XCTAssertEqual(rig.source.receiverHolds, [true], "掉线、重连没有再告诉内容源一遍")

        rig.source.reclaimAudio()
        try await rig.sourceWasTold([true, false], "内容源被告知声音不再归接收端别的音源")
        rig.source.emitAudio(2)
        try await rig.played(2, "要回去之后新会话出声了")
        starts = await rig.car.mirror.audioStarts
        XCTAssertEqual(starts, 2)
        try await rig.stop(casting)
    }

    /// 这一次投屏一开始就带着「被占」（上一次结束时正被占着、这一次是自动连上的）：头一句往上报的就是被占，
    /// 不声明声音，内容源起来之后被告知；它说要回去了，照样恢复。
    func testACastThatStartsDisplacedTellsTheSourceAndComesBackOnItsReclaim() async throws {
        let rig = Rig()
        await rig.car.changeAudioFocus(.lostPermanently)
        let casting = rig.cast(audioDisplaced: true)
        try await rig.streaming(1, "开始出帧")
        try await rig.sourceWasTold([true], "内容源起来之后被告知声音归接收端别的音源")
        rig.source.emitAudio(0)
        try await rig.pictureArrives(mark: 1, "画面到了车机")
        var (starts, steals) = await (rig.car.mirror.audioStarts, rig.car.mirror.audioFocusSteals)
        XCTAssertEqual(starts, 0, "没有声明声音")
        XCTAssertEqual(steals, 0, "车机正在放的没有被打断")
        XCTAssertEqual(rig.log.audio, [.displaced], "往上报的头一句就是被占用")

        rig.source.reclaimAudio()
        try await rig.sourceWasTold([true, false], "内容源被告知声音不再归接收端别的音源")
        rig.source.emitAudio(1)
        try await rig.played(1, "要回去之后出声了")
        (starts, steals) = await (rig.car.mirror.audioStarts, rig.car.mirror.audioFocusSteals)
        XCTAssertEqual(starts, 1)
        XCTAssertEqual(steals, 1)
        try await rig.audioLog([.displaced, .idle, .playing], "恢复后出声")
        try await rig.stop(casting)
    }

    /// 被占着的时候编排器调了 `resumeAudio()`、或者关了「传声音」：都不再是被占，内容源被告知
    /// （车载界面的源把主声音还给手机）。
    func testResumingOrPausingWhileDisplacedTellsTheSourceTheReceiverNoLongerHoldsTheSound() async throws {
        for pausing in [false, true] {
            let rig = Rig()
            let casting = rig.cast()
            try await rig.streaming(1, "开始出帧")
            rig.source.emitAudio(0)
            try await rig.played(1, "被占用之前的一包播了")
            try await rig.focus(.lostPermanently)
            try await rig.sourceWasTold([true], "内容源被告知")
            if pausing { await rig.coordinator.pauseAudio() } else { await rig.coordinator.resumeAudio() }
            XCTAssertEqual(rig.source.receiverHolds, [true, false], pausing ? "关了传声音" : "触发了恢复")
            try await rig.stop(casting)
        }
    }

    // MARK: - 被占用的时候，音乐停了一阵又开始：重新声明
    //
    // 做法：不理会车机
    // 「声音被拿走了」的通知，手机这边的播放器一重新开始播放——暂停之后再播、切歌重建了那一路——就重新声明，
    // 车机随即把出声的权拿回来。我们看不到手机的播放器，从它交来的声音里认：音乐那几路一秒以上没有响的声音、
    // 之后又响了。这一条不靠内容源那一头的配合（这里的源什么都不报）。

    /// 被占的那一刻音乐正响着，之后接着响（两包之间不到一秒）：不算重新开始——不然用户一切到车机自己的
    /// 音乐就被我们抢回来。差一点不到一秒的也不算。
    func testMusicThatKeepsPlayingWhileDisplacedDoesNotTakeTheSoundBack() async throws {
        let rig = Rig()
        let casting = rig.cast()
        try await rig.streaming(1, "开始出帧")
        rig.source.emitLoud(0)
        try await rig.played(1, "被占用之前的一包播了")
        // 投了一阵之后才被占：「一直在响」是从被占的那一刻算的，不是从钟的零点。
        rig.clock.advance(by: .seconds(5))
        try await rig.focus(.lostPermanently)
        try await rig.audioLog([.idle, .playing, .displaced], "上层得知声音被占用")
        for index in UInt8(1)...4 {
            rig.clock.advance(by: .milliseconds(index == 4 ? 999 : 600))
            rig.source.emitLoud(index)
            // 等这一包处理完再拨钟：它是在哪一刻到的，要按拨钟之前的读数算。
            try await rig.pictureArrives(mark: index, "第 \(index) 包之后的画面到了车机")
        }
        let (starts, steals) = await (rig.car.mirror.audioStarts, rig.car.mirror.audioFocusSteals)
        let indices = await rig.playedIndices()
        XCTAssertEqual(indices, [0], "被占期间的几包都没有发出去")
        XCTAssertEqual(starts, 1, "没有重新声明")
        XCTAssertEqual(steals, 0, "车机正在放的没有被打断")
        XCTAssertEqual(rig.log.audio, [.idle, .playing, .displaced])
        XCTAssertEqual(rig.returned(), [])
        try await rig.stop(casting)
    }

    /// 音乐停了一秒（手机暂停的时候照样交全是零的包，不算响）之后又响：重新声明，响的那一包就是恢复之后
    /// 的头一包。这一下把车机别的音源打断，从而把声音拿回来。
    func testMusicThatRestartsAfterAQuietSecondTakesTheSoundBack() async throws {
        let rig = Rig()
        let casting = rig.cast()
        try await rig.streaming(1, "开始出帧")
        rig.source.emitLoud(0)
        try await rig.played(1, "被占用之前的一包播了")
        try await rig.focus(.lostPermanently)
        try await rig.audioLog([.idle, .playing, .displaced], "上层得知声音被占用")
        rig.source.emitSilence()
        try await rig.pictureArrives(mark: 1, "头一包静音之后的画面到了车机")
        rig.clock.advance(by: .milliseconds(500))
        rig.source.emitSilence()
        try await rig.pictureArrives(mark: 2, "第二包静音之后的画面到了车机")
        rig.clock.advance(by: .milliseconds(500))
        rig.source.emitLoud(7)
        try await rig.played(2, "又响的那一包播了")
        let (starts, steals) = await (rig.car.mirror.audioStarts, rig.car.mirror.audioFocusSteals)
        let indices = await rig.playedIndices()
        XCTAssertEqual(indices, [0, 7], "响的那一包就是恢复之后的头一包，没有丢")
        XCTAssertEqual(starts, 2, "重新声明了声音")
        XCTAssertEqual(steals, 1)
        try await rig.audioLog([.idle, .playing, .displaced, .idle, .playing], "恢复后重新出声")
        XCTAssertEqual(rig.returned(), ["by=restart quietMs=1000"])
        try await rig.sourceWasTold([true, false], "内容源被告知声音不再归接收端别的音源")
        try await rig.stop(casting)
    }

    /// 响的是播报那一路：播报自己照发（车机别的音源只是被压低一下），不把音乐带回来。
    func testAPromptAfterAQuietSpellDoesNotBringTheMusicBack() async throws {
        let rig = Rig()
        let casting = rig.cast()
        try await rig.streaming(1, "开始出帧")
        rig.source.emitLoud(0)
        try await rig.played(1, "被占用之前的一包播了")
        try await rig.focus(.lostPermanently)
        try await rig.audioLog([.idle, .playing, .displaced], "上层得知声音被占用")
        rig.clock.advance(by: .seconds(2))
        rig.source.emitLoud(9, lane: .alternate)
        try await rig.played(2, "播报播了")
        try await rig.pictureArrives(mark: 1, "之后的画面到了车机")
        let (steals, ducks) = await (rig.car.mirror.audioFocusSteals, rig.car.mirror.audioDucksOfOtherSource)
        let indices = await rig.playedIndices()
        XCTAssertEqual(indices, [0, 9])
        XCTAssertEqual(steals, 0, "车机正在放的没有被顶掉")
        XCTAssertEqual(ducks, 1)
        XCTAssertEqual(rig.log.audio, [.idle, .playing, .displaced], "播报在响，往上报的还是被占用")
        XCTAssertEqual(rig.returned(), [])
        try await rig.stop(casting)
    }

    /// 用户关着「传声音」：音乐停了又响也不出声——那是不要声音。
    func testMusicRestartingWhileTheSoundIsTurnedOffDoesNotTurnItOn() async throws {
        let rig = Rig()
        let casting = rig.cast(audioPaused: true)
        try await rig.streaming(1, "开始出帧")
        rig.clock.advance(by: .seconds(2))
        rig.source.emitLoud(0)
        try await rig.pictureArrives(mark: 1, "画面到了车机")
        let starts = await rig.car.mirror.audioStarts
        XCTAssertEqual(starts, 0, "没有声明声音")
        XCTAssertEqual(rig.log.audio, [.idle])
        try await rig.stop(casting)
    }

    // 「又响了」是发帧循环在它自己的任务里认的，办要进编排器才办。这中间意愿变了的（用户关了「传声音」）、
    // 投屏换了一次的，都不办。那一下的先后摆不出来，下面三条直接叫编排器里办的那一步（`musicRestarted`，
    // 发帧循环认到之后叫的就是它）。

    /// 对照：意愿还是「被占」、还是这一次投屏的时候叫它，声音回来。
    func testTheRestartStepBringsTheSoundBackWhileTheCastIsStillDisplaced() async throws {
        let rig = Rig()
        let casting = rig.cast()
        try await rig.streaming(1, "开始出帧")
        rig.source.emitLoud(0)
        try await rig.played(1, "被占用之前的一包播了")
        try await rig.focus(.lostPermanently)
        try await rig.audioLog([.idle, .playing, .displaced], "上层得知声音被占用")
        let run = await rig.coordinator.audioRun
        await rig.coordinator.musicRestarted(after: .seconds(2), run: run, notes: rig.notes)
        XCTAssertEqual(rig.returned(), ["by=restart quietMs=2000"])
        rig.source.emitLoud(1)
        try await rig.played(2, "恢复之后的那一包播了")
        let starts = await rig.car.mirror.audioStarts
        XCTAssertEqual(starts, 2, "重新声明了声音")
        try await rig.stop(casting)
    }

    /// 认到之后、办之前用户关了「传声音」：不把关着的声音又打开。
    func testARestartNoticedJustBeforeTheSoundWasTurnedOffDoesNotTurnItBackOn() async throws {
        let rig = Rig()
        let casting = rig.cast()
        try await rig.streaming(1, "开始出帧")
        rig.source.emitLoud(0)
        try await rig.played(1, "被占用之前的一包播了")
        try await rig.focus(.lostPermanently)
        try await rig.audioLog([.idle, .playing, .displaced], "上层得知声音被占用")
        await rig.coordinator.pauseAudio()
        let run = await rig.coordinator.audioRun
        await rig.coordinator.musicRestarted(after: .seconds(2), run: run, notes: rig.notes)
        rig.source.emitLoud(1)
        try await rig.pictureArrives(mark: 1, "之后的画面到了车机")
        let (starts, steals) = await (rig.car.mirror.audioStarts, rig.car.mirror.audioFocusSteals)
        let indices = await rig.playedIndices()
        XCTAssertEqual(rig.returned(), [], "没有记「声音自己回来了」")
        XCTAssertEqual(indices, [0], "关着声音：之后的那一包没有发出去")
        XCTAssertEqual(starts, 1, "没有重新声明")
        XCTAssertEqual(steals, 0, "车机正在放的没有被打断")
        XCTAssertNotEqual(rig.log.audio.last, .playing)
        try await rig.stop(casting)
    }

    /// 认到的是上一次投屏的（那一次已经收场，这一次是带着「被占」自动连上的）：不算到这一次头上。
    func testARestartNoticedInAnEarlierCastDoesNotCountInTheNextOne() async throws {
        let rig = Rig()
        await rig.car.changeAudioFocus(.lostPermanently)
        let first = rig.cast(audioDisplaced: true)
        try await rig.streaming(1, "第一次投屏开始出帧")
        let earlier = await rig.coordinator.audioRun
        try await rig.stop(first)
        // 同一台车机刚停掉：亿连宿要留 200ms 冷却才再发邀请。
        rig.clock.advance(by: .milliseconds(200))

        let second = rig.cast(audioDisplaced: true)
        try await rig.streaming(2, "第二次投屏开始出帧")
        let current = await rig.coordinator.audioRun
        XCTAssertNotEqual(earlier, current, "两次投屏各有各的号")
        await rig.coordinator.musicRestarted(after: .seconds(2), run: earlier, notes: rig.notes)
        rig.source.emitLoud(0)
        try await rig.pictureArrives(mark: 1, "之后的画面到了车机")
        let (starts, steals) = await (rig.car.mirror.audioStarts, rig.car.mirror.audioFocusSteals)
        XCTAssertEqual(rig.returned(), [], "没有记「声音自己回来了」")
        XCTAssertEqual(starts, 0, "没有声明声音")
        XCTAssertEqual(steals, 0, "车机正在放的没有被打断")
        XCTAssertEqual(rig.log.audio.last, .displaced, "还是被占用")
        try await rig.stop(second)
    }

    /// 被占着的时候掉线、自动重连，新会话被按着不出声；之后音乐停了又响，新会话照样重新声明。一开始就带着
    /// 「被占」的那一次投屏也一样。
    func testMusicRestartingAfterAReconnectOrInACastThatStartedDisplacedTakesTheSoundBack() async throws {
        do {
            let rig = Rig()
            let casting = rig.cast()
            try await rig.streaming(1, "开始出帧")
            rig.source.emitLoud(0)
            try await rig.played(1, "被占用之前的一包播了")
            try await rig.focus(.lostPermanently)
            try await rig.audioLog([.idle, .playing, .displaced], "上层得知声音被占用")
            try await rig.dropAndWaitForBackoff()
            try await rig.reconnect(streaming: 2)
            rig.clock.advance(by: .seconds(1))
            rig.source.emitLoud(5)
            try await rig.played(2, "重连之后又响的那一包播了")
            let starts = await rig.car.mirror.audioStarts
            XCTAssertEqual(starts, 2)
            XCTAssertEqual(rig.returned().count, 1)
            try await rig.stop(casting)
        }
        do {
            let rig = Rig()
            await rig.car.changeAudioFocus(.lostPermanently)
            let casting = rig.cast(audioDisplaced: true)
            try await rig.streaming(1, "开始出帧")
            rig.source.emitLoud(0)
            try await rig.pictureArrives(mark: 1, "画面到了车机")
            var starts = await rig.car.mirror.audioStarts
            XCTAssertEqual(starts, 0, "开头那一包不算重新开始：从投屏开始还不到一秒")
            rig.clock.advance(by: .seconds(1))
            rig.source.emitLoud(1)
            try await rig.played(1, "停了一秒之后又响的那一包播了")
            starts = await rig.car.mirror.audioStarts
            XCTAssertEqual(starts, 1)
            try await rig.audioLog([.displaced, .idle, .playing], "恢复后出声")
            try await rig.stop(casting)
        }
    }

    // MARK: - 用户关着「传声音」

    /// 这次投屏一开始声音就关着：哪条会话都不声明声音，自动重连之后的也不。打开之后才出声。
    func testWithSoundTurnedOffNoSessionEverDeclaresIt() async throws {
        let rig = Rig()
        let casting = rig.cast(audioPaused: true)
        try await rig.streaming(1, "开始出帧")
        for index in UInt8(0)...1 { rig.source.emitAudio(index) }
        try await rig.pictureArrives(mark: 1, "第一条会话的画面到了车机")
        var starts = await rig.car.mirror.audioStarts
        XCTAssertEqual(starts, 0, "第一条会话没有声明声音")

        try await rig.dropAndWaitForBackoff()
        try await rig.reconnect(streaming: 2)
        rig.source.emitAudio(2)
        try await rig.pictureArrives(mark: 2, "重连后的会话画面到了车机")
        starts = await rig.car.mirror.audioStarts
        XCTAssertEqual(starts, 0, "重连后的会话也没有声明声音")
        XCTAssertEqual(rig.log.audio, [.idle], "往上报的一直是「没在送」")

        await rig.coordinator.resumeAudio()
        rig.source.emitAudio(3)
        try await rig.played(1, "打开之后出声了")
        let indices = await rig.playedIndices()
        XCTAssertEqual(indices, [3])
        try await rig.audioLog([.idle, .playing], "打开之后出声")
        try await rig.stop(casting)
    }

    /// 投屏中关掉声音：车机收到停止（AudioStop），之后没有声音数据，画面照常；这期间自动重连，
    /// 新会话也不声明声音；再打开才重新声明、出声。
    func testTurningSoundOffMidCastStopsTheCarAndSurvivesAReconnect() async throws {
        let rig = Rig()
        let casting = rig.cast()
        try await rig.streaming(1, "开始出帧")
        rig.source.emitAudio(0)
        try await rig.played(1, "关之前的一包播了")

        await rig.coordinator.pauseAudio()
        let car = rig.car
        try await waitUntil("车机收到 AudioStop", timeoutSeconds: 10) { await car.mirror.audioStops == 1 }
        rig.source.emitAudio(1)
        try await rig.pictureArrives(mark: 1, "关着声音，画面照常到车机")
        try await rig.audioLog([.idle, .playing, .idle], "往上报「没在送」")

        try await rig.dropAndWaitForBackoff()
        try await rig.reconnect(streaming: 2)
        rig.source.emitAudio(2)
        try await rig.pictureArrives(mark: 2, "重连后的会话画面到了车机")
        var starts = await rig.car.mirror.audioStarts
        XCTAssertEqual(starts, 1, "关着的时候重连，新会话没有声明声音")

        await rig.coordinator.resumeAudio()
        rig.source.emitAudio(3)
        try await rig.played(2, "再打开之后的那一包播了")
        starts = await rig.car.mirror.audioStarts
        let indices = await rig.playedIndices()
        XCTAssertEqual(indices, [0, 3])
        XCTAssertEqual(starts, 2)
        try await rig.audioLog([.idle, .playing, .idle, .playing], "再打开之后上层得知重新出声")
        try await rig.stop(casting)
    }

    /// 不在投屏中时要求停声音：不带到之后开始的投屏里（那一次声音关不关由它自己的起始参数定）。
    func testAskingToPauseWhileNotCastingDoesNotCarryIntoTheNextCast() async throws {
        let rig = Rig()
        await rig.coordinator.pauseAudio()
        let casting = rig.cast()
        try await rig.streaming(1, "开始出帧")
        rig.source.emitAudio(0)
        try await rig.played(1, "照常出声")
        try await rig.stop(casting)
    }

    // MARK: - 「停」和「恢复」挨得很近

    /// 一条可以把「停」「恢复」卡住的会话：记下两个动作到达的先后，被卡住的那个要等用例放行才返回。
    private final class GatedSession: SinkSession, @unchecked Sendable {
        let negotiated = NegotiatedFormat(
            width: 1280, height: 720, fps: 30, videoCodec: .h264, hasAudio: true)
        var inputEvents: AsyncStream<InputEvent> { AsyncStream { $0.finish() } }
        private let lock = NSLock()
        private var log: [String] = []
        private var gated: Set<String>
        private var waiting: [String: CheckedContinuation<Void, Never>] = [:]
        private var teardowns = 0
        private let ended = OneShotSignal()

        init(gated: Set<String>) { self.gated = gated }

        var calls: [String] { lock.withLock { log } }
        var teardownCount: Int { lock.withLock { teardowns } }

        func send(_ frame: MediaFrame) async throws {}
        func closed() async { _ = await ended.wait() }
        func teardown() async {
            lock.withLock { teardowns += 1 }
            ended.fire()
        }
        func pauseAudio() async { await arrive("pause") }
        func resumeAudio() async { await arrive("resume") }

        private func arrive(_ name: String) async {
            let mustWait = lock.withLock { () -> Bool in
                log.append(name)
                return gated.contains(name)
            }
            guard mustWait else { return }
            await withCheckedContinuation { continuation in
                let alreadyReleased = lock.withLock { () -> Bool in
                    if !gated.contains(name) { return true }
                    waiting[name] = continuation
                    return false
                }
                if alreadyReleased { continuation.resume() }
            }
        }

        /// 放行被卡住的那个动作（之后再来的同名动作不再卡）。
        func release(_ name: String) {
            let continuation = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                gated.remove(name)
                return waiting.removeValue(forKey: name)
            }
            continuation?.resume()
        }
    }

    private struct GatedSink: ProjectionSink {
        let id = SinkID("gated")
        let capabilities = SinkCapabilities(
            codecs: [.h264], maxWidth: 1920, maxHeight: 1080, maxFPS: 30, wantsAudio: true, sendsInput: false)
        let session: GatedSession

        func discover(env: RuntimeEnv) -> AsyncStream<DiscoveredPeer> { AsyncStream { $0.finish() } }
        func connect(to peer: DiscoveredPeer, env: RuntimeEnv) async throws -> any SinkSession { session }
    }

    private func castGated(_ session: GatedSession, audioPaused: Bool = false) -> (
        SessionCoordinator, ManualSource, Task<Void, any Error>
    ) {
        let coordinator = SessionCoordinator()
        let source = ManualSource()
        let sink = GatedSink(session: session)
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: InMemoryFabric())
        let peer = DiscoveredPeer(id: "gated", name: "卡得住的接收端", sinkID: sink.id)
        let casting = Task {
            try await coordinator.run(
                source: source, sink: sink, peer: peer, env: env, audioPaused: audioPaused)
        }
        return (coordinator, source, casting)
    }

    private func finish(_ casting: Task<Void, any Error>) async throws {
        casting.cancel()
        _ = try await withTimeout("停止投屏", seconds: 10) { await casting.result }
    }

    /// 用户关掉声音、马上又打开，而「停」还卡在路上没返回：最后算数的是「打开」。「停」返回之后
    /// 编排器要再对会话说一次「恢复」——两个动作到达会话的先后说不准，不补这一下，可能停在没声音上。
    func testAResumeThatOvertakesAPauseStillInFlightWins() async throws {
        let session = GatedSession(gated: ["pause"])
        let (coordinator, source, casting) = castGated(session)
        try await waitUntil("投屏开始", timeoutSeconds: 10) { source.startCount == 1 }

        let pausing = Task { await coordinator.pauseAudio() }
        try await waitUntil("「停」到了会话，卡着", timeoutSeconds: 10) { session.calls == ["pause"] }
        try await withTimeout("「恢复」不该被卡着的「停」拖住", seconds: 10) { await coordinator.resumeAudio() }
        XCTAssertEqual(session.calls, ["pause", "resume"])
        session.release("pause")
        try await withTimeout("「停」返回", seconds: 10) { await pausing.value }
        XCTAssertEqual(session.calls, ["pause", "resume", "resume"], "最后到会话的是「恢复」")
        try await finish(casting)
    }

    /// 反过来：「恢复」卡在路上时用户又关掉，最后算数的是「关」。
    func testAPauseThatOvertakesAResumeStillInFlightWins() async throws {
        let session = GatedSession(gated: ["resume"])
        let (coordinator, source, casting) = castGated(session)
        try await waitUntil("投屏开始", timeoutSeconds: 10) { source.startCount == 1 }

        let resuming = Task { await coordinator.resumeAudio() }
        try await waitUntil("「恢复」到了会话，卡着", timeoutSeconds: 10) { session.calls == ["resume"] }
        try await withTimeout("「停」不该被卡着的「恢复」拖住", seconds: 10) { await coordinator.pauseAudio() }
        XCTAssertEqual(session.calls, ["resume", "pause"])
        session.release("resume")
        try await withTimeout("「恢复」返回", seconds: 10) { await resuming.value }
        XCTAssertEqual(session.calls, ["resume", "pause", "pause"], "最后到会话的是「停」")
        try await finish(casting)
    }

    /// 新会话刚建好、编排器正按着它不让出声（那一下还卡在路上），这时触发恢复：这条会话照常出声。
    func testAResumeWhileANewSessionIsStillBeingHeldBackWins() async throws {
        let session = GatedSession(gated: ["pause"])
        let (coordinator, source, casting) = castGated(session, audioPaused: true)
        try await waitUntil("新会话被按住的那一下卡着", timeoutSeconds: 10) { session.calls == ["pause"] }

        try await withTimeout("「恢复」不该被卡着的那一下拖住", seconds: 10) { await coordinator.resumeAudio() }
        XCTAssertEqual(session.calls, ["pause", "resume"])
        session.release("pause")
        try await waitUntil("编排器补了一次「恢复」，投屏开始", timeoutSeconds: 10) {
            session.calls == ["pause", "resume", "resume"] && source.startCount == 1
        }
        try await finish(casting)
    }

    /// 新会话正被按着不让出声（那一下还卡在路上）时用户喊停：这条会话拆掉，内容源不启动。
    func testStoppingWhileANewSessionIsBeingHeldBackNeverStartsTheSource() async throws {
        let session = GatedSession(gated: ["pause"])
        let (_, source, casting) = castGated(session, audioPaused: true)
        try await waitUntil("新会话被按住的那一下卡着", timeoutSeconds: 10) { session.calls == ["pause"] }

        casting.cancel()
        session.release("pause")
        let outcome = try await withTimeout("投屏结束", seconds: 10) { await casting.result }
        guard case .failure(let error) = outcome, error is CancellationError else {
            return XCTFail("喊停应当以「已取消」结束，实际 \(outcome)")
        }
        XCTAssertEqual(source.startCount, 0, "内容源没有被启动")
        XCTAssertEqual(session.teardownCount, 1, "刚建好的会话拆掉了")
    }
}
