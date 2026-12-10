import CastLinkCore
import CastLinkPorts
import EasyConnProtocol
import EasyConnSink
import Foundation
import Simulation
import XCTest

/// 业务口第二条（手机问、车机答）上的心跳。
///
/// 这条连接上只有手机发的东西（声音、通话、导航），声音数据车机不回执；不传声音时上面什么都没有。
/// 它半死了手机不知道，表现就是「画面正常、声音没了」。所以手机每 2 秒在上面发一个心跳（`0x70000000`），
/// 车机会答（`0x70000001`，带回包头里的序号；真接收端实测 150 / 150）。发出去的心跳迟迟没有应答，
/// 这条连接就是卡住了。业务口第一条上不能这么做：那条是车机发起的一问一答，手机多发一个包，
/// 车机此后读到的应答全部错一位。
///
/// 这里的会话大多让车机退到后台再看：那时画面两条口不在，只剩业务口两条，时间上的事都由虚拟时钟定
/// （车机每 3 秒一个心跳、手机每 2 秒一个心跳），没有别的通道掺进来。车机在后台时判活是放宽的
/// （12 秒，不做通道之间的对照，见 `EasyConnLiveness.awaySilenceLimit`）。
final class EasyConnP2CHeartbeatTests: XCTestCase {
    private struct Rig {
        let clock = VirtualClock()
        let fabric = InMemoryFabric()
        let car: VirtualEasyConnCar
        let env: RuntimeEnv
        let notes = RecordingNotes()
        let sink: EasyConnReverseSink
        let peer = DiscoveredPeer(id: "car:10930", name: "亿连车机", sinkID: SinkID("easyconn.reverse"))

        /// 留在投屏页面看的那一条用例里，车机在控制口上也发心跳（每秒一个）。
        let controlHeartbeats: Bool

        /// - Parameter stayingOnTheMirror: 车机留在投屏页面：只取一帧就不再拉帧（之后视频口上没有按真实
        ///   时间来的东西），控制口上每秒一个心跳——时间上的事还是都由虚拟时钟定。
        init(liveness: EasyConnLiveness = .standard, stayingOnTheMirror: Bool = false) {
            // 留在投屏页面的那一条：没帧可发时不回保活的空帧（那是按真实时间来的），车机就只拉一次。
            sink = EasyConnReverseSink(
                // 起播前垫的那段静音关掉：这里按包数核车机收到的声音。
                pullHoldNanos: stayingOnTheMirror ? 0 : 80_000_000, audioCushion: nil, liveness: liveness,
                inviteCooldown: nil)
            controlHeartbeats = stayingOnTheMirror
            car = VirtualEasyConnCar(
                width: 1908, height: 672, pullCount: stayingOnTheMirror ? 1 : 1_000_000,
                enforceFirstFrameCheck: true,
                disconnectSettleTime: VirtualEasyConnCar.measuredDisconnectSettleTime,
                heartbeatInterval: VirtualEasyConnCar.measuredHeartbeatInterval,
                controlHeartbeatInterval: stayingOnTheMirror
                    ? VirtualEasyConnCar.measuredControlHeartbeatInterval : nil)
            env = RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: fabric, notes: notes)
            car.start(env: RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: fabric))
        }

        /// 连上，给车机一帧画面：它取完这一帧就不再拉帧，留在投屏页面。返回时虚拟时钟在第 0 秒。
        func connectWithTheCarStayingOnTheMirror() async throws -> any SinkSession {
            let (sink, peer, env, car) = (self.sink, self.peer, self.env, self.car)
            let session = try await withTimeout("连上虚拟车机", seconds: 10) {
                try await sink.connect(to: peer, env: env)
            }
            let keyframe = VideoFrame(
                codec: .h264, annexB: SyntheticH264.keyframe(displayWidth: 1904, displayHeight: 672),
                ptsNanos: 0, keyframe: true)
            try await session.send(.video(keyframe))
            try await waitUntil("车机取完了那一帧", timeoutSeconds: 10) { await car.mirror.repliesSent }
            return session
        }

        /// 连上，并让车机退到后台（等它的通知送到）。返回时虚拟时钟在第 0.5 秒。
        func connectWithTheCarInTheBackground() async throws -> any SinkSession {
            let (sink, peer, env) = (self.sink, self.peer, self.env)
            let session = try await withTimeout("连上虚拟车机", seconds: 10) {
                try await sink.connect(to: peer, env: env)
            }
            let notes = self.notes
            await car.goToBackground()
            try await waitUntil("手机发现画面两口关了", timeoutSeconds: 10) {
                notes.notes(about: "easyconn.mirror.closed").count == 1
            }
            clock.advance(by: VirtualEasyConnCar.measuredBackgroundAnnounceDelay)
            try await waitUntil("手机知道车机在后台了", timeoutSeconds: 10) {
                notes.notes(about: "easyconn.background").count == 1
            }
            return session
        }

        /// 把钟拨到第 `seconds` 秒（从连上算起），一步不超过 1 秒；每一步等到点的车机心跳都被手机应答、
        /// 到点的手机心跳车机都处理了（答了，或者被拨成不应答、决定不答）、车机的应答手机也处理了，
        /// 再走下一步。
        func advance(to seconds: Double, heartbeats: Bool = true) async throws {
            let car = self.car
            let target = Int64((seconds * 1_000_000_000).rounded())
            while clock.now().nanos < target {
                let step = min(target - clock.now().nanos, 1_000_000_000)
                clock.advance(by: TimeSpan(nanos: step))
                // 手机的心跳从握完手（第 0 秒）起每 2 秒一个（没关掉的话）。
                let phoneBeatsDue = heartbeats ? Int(clock.now().nanos / 2_000_000_000) : 0
                // 控制口上的心跳从握完手起每秒一个，上一个被应答了才排下一个。
                let controlBeatsDue = controlHeartbeats ? Int(clock.now().nanos / 1_000_000_000) : 0
                do {
                    try await waitUntil("到点的心跳都送到了", timeoutSeconds: 10) {
                        let (answered, settled, control) = await (
                            car.mirror.heartbeatsAnswered, car.mirror.p2cHeartbeatsSettled,
                            car.mirror.controlHeartbeatsAnswered
                        )
                        return answered >= car.heartbeatsDue && settled >= phoneBeatsDue
                            && control >= controlBeatsDue
                    }
                    // 车机对手机心跳的应答，等手机处理了再拨下一步：手机按处理到应答的那一刻算「多久没应答」，
                    // 应答还在路上而钟已经拨过去，它看到的就是没应答。（车机被拨成不应答时这一句什么都不做。）
                    await car.syncP2C()
                } catch {
                    let (answered, received, control) = await (
                        car.mirror.heartbeatsAnswered, car.mirror.p2cHeartbeatsSettled,
                        car.mirror.controlHeartbeatsAnswered
                    )
                    XCTFail(
                        "第 \(Double(clock.now().nanos) / 1e9) 秒：车机的心跳应答了 \(answered) / \(car.heartbeatsDue)，"
                            + "手机的心跳到了 \(received) / \(phoneBeatsDue)，控制口的心跳应答了 \(control) / "
                            + "\(controlBeatsDue)；判活记的：\(notes.notes(about: "easyconn.liveness"))")
                    throw error
                }
            }
        }
    }

    /// 会话有没有判失败。
    private final class Failure: @unchecked Sendable {
        private let lock = NSLock()
        private var failed = false

        init(_ session: any SinkSession) {
            Task {
                await session.closed()
                self.lock.withLock { self.failed = true }
            }
        }

        var happened: Bool { lock.withLock { failed } }
    }

    private func sound(_ index: UInt8) -> MediaFrame {
        .audio(
            AudioFrame(
                encoding: .pcm, payload: Data([index, 0, 0, 0]), ptsNanos: 0, sampleRate: 48000, channels: 2))
    }

    /// 每 2 秒一个（差 1 毫秒不发），车机在后台照发；车机都答了，会话一直活着，
    /// 车机那头没有把它当成不认得的命令。
    func testAHeartbeatGoesOutEveryTwoSecondsAlsoWhileTheCarIsInTheBackground() async throws {
        let rig = Rig()
        let session = try await rig.connectWithTheCarInTheBackground()
        let failure = Failure(session)
        let car = rig.car

        try await rig.advance(to: 1.999)
        try await Task.sleep(nanoseconds: 50_000_000)
        let early = await car.mirror.p2cHeartbeatsReceived
        XCTAssertEqual(early, 0, "差 1 毫秒到 2 秒：还没发")
        try await rig.advance(to: 2.0)
        let first = await car.mirror.p2cHeartbeatsReceived
        XCTAssertEqual(first, 1)

        try await rig.advance(to: 61)
        let (beats, unsupported, unsolicited) = await (
            car.mirror.p2cHeartbeatsReceived, car.mirror.unsupportedP2C, car.mirror.unsolicitedC2P
        )
        XCTAssertEqual(beats, 30, "一分钟 30 个，节拍不漂")
        XCTAssertEqual(unsupported, [], "车机认得这条命令")
        XCTAssertEqual(unsolicited, [], "心跳没有发到业务口第一条上去")
        XCTAssertFalse(failure.happened)
        XCTAssertEqual(rig.notes.notes(about: "easyconn.p2c.heartbeat.unanswered").count, 0)
        XCTAssertEqual(rig.notes.notes(about: "easyconn.liveness").count, 0)
        await session.teardown()
    }

    /// 心跳和声音走同一条连接：声音一包不少、次序不乱，声明只发过一次。
    func testHeartbeatsDoNotDisturbTheSound() async throws {
        let rig = Rig()
        let session = try await rig.connectWithTheCarInTheBackground()
        let car = rig.car
        for second in 1...20 {
            try await session.send(sound(UInt8(second)))
            try await rig.advance(to: Double(second))
        }
        try await waitUntil("20 包声音都到了车机", timeoutSeconds: 10) { await car.recorder.audioCount() == 20 }
        let played = await car.recorder.frames.compactMap { frame -> UInt8? in
            if case .audio(let audio) = frame { return audio.payload.first }
            return nil
        }
        let (starts, beats) = await (car.mirror.audioStarts, car.mirror.p2cHeartbeatsReceived)
        XCTAssertEqual(played, Array(1...20), "次序和发的一样")
        XCTAssertEqual(starts, 1)
        XCTAssertEqual(beats, 10)
        await session.teardown()
    }

    /// 车机在后台时这条连接变成了只进不出（车机收得到、应答回不来），业务口第一条照常：心跳发出去
    /// 12 秒没有应答就判（差 1 毫秒不判），不用等到所有通道都没动静；这期间业务口第一条一直有包，也不拿
    /// 它来对照着提前判。记一笔说明是哪条通道、为什么。
    func testTheChannelGoingDeafWhileTheCarIsAwayIsNoticedTwelveSecondsAfterTheUnansweredHeartbeat()
        async throws
    {
        let rig = Rig()
        let session = try await rig.connectWithTheCarInTheBackground()
        let failure = Failure(session)
        let car = rig.car
        // 头三个心跳（第 2、4、6 秒）都答了：这台车机会答。
        try await rig.advance(to: 6.5)
        car.setAnswersP2CHeartbeats(false)
        // 第 8 秒的心跳没有应答。业务口第一条上车机的心跳照常（第 9、12、15、18 秒），四条加起来一直有动静。
        try await rig.advance(to: 19.999)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(failure.happened, "第 8 秒发的心跳，差 1 毫秒到 12 秒：不判")
        rig.clock.advance(by: .milliseconds(1))
        try await waitUntil("心跳 12 秒没有应答：判", timeoutSeconds: 10) { failure.happened }
        let verdict = try XCTUnwrap(rig.notes.notes(about: "easyconn.liveness").first)
        XCTAssertEqual(verdict["rule"], "channel-silent")
        XCTAssertEqual(verdict["channel"], "p2c")
        XCTAssertEqual(verdict["silentMillis"], "12000")
        await session.teardown()
    }

    /// 车机在投屏页面时这条连接变成了只进不出：别的通道通着，所以不用等满 6 秒。第 8 秒发的心跳没有
    /// 应答，满 4.7 秒（第 12.7 秒）起嫌疑——控制口第 12 秒刚收到过心跳，网络是通的；要等别的通道
    /// 再来一个新包才算数，那是第 13 秒控制口的心跳：差 1 毫秒不判，到了就判。
    /// （真车的视频口一直在拉帧，新包随时有，那就是起嫌疑之后 0.25 秒。）
    func testTheChannelGoingDeafWhileThePictureIsShowingIsCaughtByComparingWithTheOtherChannels()
        async throws
    {
        let rig = Rig(stayingOnTheMirror: true)
        let session = try await rig.connectWithTheCarStayingOnTheMirror()
        let failure = Failure(session)
        // 拨到整秒上停：控制口的心跳是「上一个被应答之后歇 1 秒」，停在半秒上它的节拍就跟着挪了。
        try await rig.advance(to: 7.0)
        rig.car.setAnswersP2CHeartbeats(false)
        try await rig.advance(to: 12.0)
        for moment in [12.7, 12.95, 12.999] { try await rig.advance(to: moment) }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(failure.happened, "起了嫌疑，别的通道还没有新包：不判")
        rig.clock.advance(by: .milliseconds(1))
        try await waitUntil("别的通道的新包到了：判卡住", timeoutSeconds: 10) { failure.happened }
        let verdict = try XCTUnwrap(rig.notes.notes(about: "easyconn.liveness").first)
        XCTAssertEqual(verdict["rule"], "channel-stalled")
        XCTAssertEqual(verdict["channel"], "p2c")
        XCTAssertEqual(verdict["silentMillis"], "5000")
        XCTAssertTrue(["control", "c2p"].contains(verdict["witness"] ?? ""), "\(verdict)")
        await session.teardown()
    }

    /// 断了一下网，业务口第二条上第 8 秒发的那个心跳 4.4 秒之后才等到应答（测试台真车机应用上量到的最晚是
    /// 4.44 秒），别的口早就通着：不因此把整条会话拆了重连——它自己回来了。这一次记一笔（哪条口、等了多久）。
    /// 改之前（门槛 3.3 秒）：心跳发出 3.3 秒起嫌疑，第 12 秒控制口的心跳一到就判，整条重连——画面已经回来了
    /// 又拆、声音断、发邀请。
    func testAnAnswerThatComesBackAfterFourPointFourSecondsDoesNotReconnect() async throws {
        let rig = Rig(stayingOnTheMirror: true)
        let session = try await rig.connectWithTheCarStayingOnTheMirror()
        let failure = Failure(session)
        try await rig.advance(to: 7.0)
        rig.car.setAnswersP2CHeartbeats(false)
        try await rig.advance(to: 12.0)
        try await rig.advance(to: 12.4)
        XCTAssertFalse(failure.happened, "心跳发出 4.4 秒、别的口通着：还不判")
        rig.car.setAnswersP2CHeartbeats(true)
        await rig.car.answerHeldP2CHeartbeats()
        let notes = rig.notes
        try await waitUntil("晚到的应答手机处理了", timeoutSeconds: 10) {
            !notes.notes(about: "easyconn.revived").isEmpty
        }
        // 回到整秒上再往下拨：控制口的心跳是「上一个被应答之后歇 1 秒」，从半秒上一秒一秒拨它的节拍就跟着挪了。
        try await rig.advance(to: 13.0)
        try await rig.advance(to: 20.0)
        XCTAssertFalse(failure.happened, "之后照常")
        XCTAssertEqual(rig.notes.notes(about: "easyconn.liveness").count, 0, "判活没有动手")
        XCTAssertEqual(
            rig.notes.notes(about: "easyconn.revived").map { note in
                note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
            }, ["channel=p2c afterMs=4400"])
        await session.teardown()
    }

    /// 从头到尾都不应答这种心跳的车机（别的版本说不准）：不因此拆会话——它没表现出「会应答」，
    /// 就不拿应答来判它。记一笔（一条会话只记一次），诊断时看得出这台车机不答。
    func testACarThatNeverAnswersIsNotCondemnedForIt() async throws {
        let rig = Rig()
        rig.car.setAnswersP2CHeartbeats(false)
        let session = try await rig.connectWithTheCarInTheBackground()
        let failure = Failure(session)
        try await rig.advance(to: 60)
        XCTAssertFalse(failure.happened)
        XCTAssertEqual(rig.notes.notes(about: "easyconn.p2c.heartbeat.unanswered").count, 1)
        XCTAssertEqual(rig.notes.notes(about: "easyconn.liveness").count, 0)
        let beats = await rig.car.mirror.p2cHeartbeatsReceived
        XCTAssertEqual(beats, 30, "照发不误")
        await session.teardown()
    }

    /// 不要这种心跳（配置里关掉）：一个都不发。
    func testWithTheIntervalSetToNilNoHeartbeatIsSent() async throws {
        let rig = Rig(liveness: EasyConnLiveness(p2cHeartbeatInterval: nil))
        let session = try await rig.connectWithTheCarInTheBackground()
        try await rig.advance(to: 30, heartbeats: false)
        let beats = await rig.car.mirror.p2cHeartbeatsReceived
        XCTAssertEqual(beats, 0)
        await session.teardown()
    }
}
