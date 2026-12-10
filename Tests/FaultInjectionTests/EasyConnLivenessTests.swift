import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import EasyConnSink

/// 亿连会话的判活看门狗，用虚拟时钟逐秒核对：多久没动静算死、什么算动静、收尾时定时器撤不撤。
final class EasyConnLivenessTests: XCTestCase {
    private struct Rig {
        let clock: VirtualClock
        let car: ScriptedEasyConnCar
        let session: any SinkSession
        let inputEnded: Locked<Bool>
        let notes: RecordingNotes

        /// 发一帧试试：会话已被判死则抛错。
        func isAlive() async -> Bool {
            let frame = VideoFrame(
                codec: .h264, annexB: ScriptedFrames.keyframe(0, width: 1904, height: 672), ptsNanos: 0,
                keyframe: true)
            return (try? await session.send(.video(frame))) != nil
        }

        /// 车机僵住，并等在途的包都落地（之后虚拟时钟上的「最近一次动静」不再变）：僵住之前它发出去的每个
        /// 心跳、拉帧请求都等到了手机的应答（手机先记下收到、再应答，见 `ScriptedEasyConnCar.isSettled`）。
        /// 原来是真睡 60 毫秒等它们落地，机器忙的时候不够——落地晚了就记在拨过之后的时刻上。
        func freezeCar(file: StaticString = #filePath, line: UInt = #line) async throws {
            car.freeze(true)
            let car = self.car
            try await waitUntil("车机僵住之前发的包都有了应答", timeoutSeconds: 10, file: file, line: line) {
                car.isSettled
            }
        }

        /// 等会话记下的「最近一次动静」落在钟此刻的读数上：车机刚发的那个包到了、记上了。拨钟之前等它。
        func waitUntilHeardNow(_ what: String, file: StaticString = #filePath, line: UInt = #line)
            async throws
        {
            let (clock, session) = (self.clock, self.session as? EasyConnReverseSession)
            try await waitUntil(what, timeoutSeconds: 10, file: file, line: line) {
                session?.lastHeardFromTheCarNanos == clock.now().nanos
            }
        }
    }

    /// - Parameter heartbeatNanos: 车机控制心跳的间隔；给一个很大的值相当于不发。
    private func connect(
        liveness: TimeSpan?, heartbeatNanos: UInt64 = 10_000_000
    ) async throws -> Rig {
        let clock = VirtualClock()
        let wire = InMemoryFabric(clock: clock)
        let notes = RecordingNotes()
        let env = RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: wire, notes: notes)
        let car = ScriptedEasyConnCar(fabric: wire, heartbeatNanos: heartbeatNanos)
        try car.start()
        let sink = EasyConnReverseSink(handshakeTimeoutNanos: 5_000_000_000, livenessTimeout: liveness)
        let session = try await sink.connect(
            to: DiscoveredPeer(id: "car:10930", name: "scripted", sinkID: sink.id), env: env)
        let inputEnded = Locked(false)
        let events = session.inputEvents
        Task {
            for await _ in events {}
            inputEnded.set(true)
        }
        return Rig(clock: clock, car: car, session: session, inputEnded: inputEnded, notes: notes)
    }

    /// 最后一个包之后满 6 秒就判，差 1 毫秒不判。（以前每 1.5 秒查一次、要「超过」6 秒才判，实际落在
    /// 6 到 7.5 秒之间；测试台上断网 7 秒的那一格因此两边都在干等。）
    func testSessionDiesExactlyWhenTheLimitOfSilenceIsUp() async throws {
        let rig = try await connect(liveness: .seconds(6))
        try await rig.freezeCar()
        rig.clock.advance(by: .milliseconds(5999))
        let aliveJustBefore = await rig.isAlive()
        XCTAssertTrue(aliveJustBefore, "差 1 毫秒到 6 秒：还不判")
        XCTAssertFalse(rig.inputEnded.value)

        rig.clock.advance(by: .milliseconds(1))
        let inputEnded = rig.inputEnded
        try await waitUntil("满 6 秒没动静：会话判死，输入流结束") { inputEnded.value }
        let aliveAfter = await rig.isAlive()
        XCTAssertFalse(aliveAfter, "判死之后 send 抛错，上层据此重连")
        XCTAssertEqual(rig.clock.pendingCount, 0, "判死后看门狗的定时器不再挂着")
        await rig.session.teardown()
        await rig.car.shutdown()
    }

    /// 时限从**最后一个包**算起，不是从上一次检查算起：中途来过一个包，就恰好在那个包之后 6 秒判。
    func testTheLimitRunsFromTheLastPacketNotFromTheLastCheck() async throws {
        let rig = try await connect(liveness: .seconds(6))
        try await rig.freezeCar()
        rig.clock.advance(by: .milliseconds(4300))
        await rig.car.sendBusinessHeartbeat()
        try await rig.waitUntilHeardNow("这个包落地：最近一次动静在第 4.3 秒")
        rig.clock.advance(by: .milliseconds(5999))  // 第 10.299 秒
        let aliveJustBefore = await rig.isAlive()
        XCTAssertTrue(aliveJustBefore, "距最后一个包差 1 毫秒到 6 秒：还不判")
        XCTAssertEqual(rig.clock.pendingDelays, [.milliseconds(1)], "下一次检查就排在满 6 秒的那一刻")
        rig.clock.advance(by: .milliseconds(1))
        let inputEnded = rig.inputEnded
        try await waitUntil("距最后一个包满 6 秒：判死") { inputEnded.value }
        await rig.session.teardown()
        await rig.car.shutdown()
    }

    /// 控制心跳、拉帧请求、业务包：车机发来的任何一种都算动静。
    func testEveryKindOfInboundPacketCountsAsLife() async throws {
        // 只有拉帧（不发控制心跳）。
        let pulling = try await connect(liveness: .seconds(6), heartbeatNanos: 3_600_000_000_000)
        try await pulling.freezeCar()
        pulling.clock.advance(by: .seconds(5))
        pulling.car.freeze(false)
        try await pulling.waitUntilHeardNow("拉帧请求到了：最近一次动静挪到第 5 秒")
        try await pulling.freezeCar()
        pulling.clock.advance(by: .seconds(5))  // 第 10 秒：距上次动静 5 秒
        let stillAlive = await pulling.isAlive()
        XCTAssertTrue(stillAlive, "拉帧请求刷新了判活")
        await pulling.session.teardown()
        await pulling.car.shutdown()

        // 只有控制心跳（不拉帧）。
        let beating = try await connect(liveness: .seconds(6))
        beating.car.holdPulls(true)
        try await beating.freezeCar()
        beating.clock.advance(by: .seconds(5))
        beating.car.freeze(false)  // 心跳恢复，拉帧仍停着
        try await beating.waitUntilHeardNow("控制心跳到了：最近一次动静挪到第 5 秒")
        try await beating.freezeCar()
        beating.clock.advance(by: .seconds(5))
        let beatingAlive = await beating.isAlive()
        XCTAssertTrue(beatingAlive, "控制心跳刷新了判活")
        await beating.session.teardown()
        await beating.car.shutdown()

        // 只有业务通道上的包。
        let business = try await connect(liveness: .seconds(6))
        try await business.freezeCar()
        business.clock.advance(by: .seconds(5))
        await business.car.sendBusinessHeartbeat()
        try await business.waitUntilHeardNow("业务心跳到了：最近一次动静挪到第 5 秒")
        business.clock.advance(by: .seconds(5))
        let businessAlive = await business.isAlive()
        XCTAssertTrue(businessAlive, "业务通道上的包刷新了判活")
        business.clock.advance(by: .seconds(3))  // 距那个业务包 8 秒
        let inputEnded = business.inputEnded
        try await waitUntil("之后再无动静：照样判死") { inputEnded.value }
        await business.session.teardown()
        await business.car.shutdown()
    }

    func testNoLimitMeansNeverDeclaredDead() async throws {
        let rig = try await connect(liveness: nil)
        try await rig.freezeCar()
        XCTAssertEqual(rig.clock.pendingCount, 0, "不判活就不挂定时器")
        rig.clock.advance(by: .seconds(3600))
        let alive = await rig.isAlive()
        XCTAssertTrue(alive)
        await rig.session.teardown()
        await rig.car.shutdown()
    }

    func testTeardownCancelsTheWatchdog() async throws {
        let rig = try await connect(liveness: .seconds(6))
        let clock = rig.clock
        try await waitUntil("握完手开始判活：挂着一个检查定时器") { clock.pendingCount == 1 }
        rig.clock.advance(by: .seconds(4))
        try await rig.waitUntilHeardNow("车机的包照常在到：最近一次动静挪到第 4 秒")
        rig.clock.advance(by: .seconds(4))  // 第 6 秒的那次检查过了：没到时限，按最后一个包重排
        // （车机没僵住，包一直在到，重排到哪一刻随最后一个包而定；排得准不准由上面僵住的那两条核。）
        XCTAssertEqual(rig.clock.pendingCount, 1, "每次检查后只续一个")
        await rig.session.teardown()
        XCTAssertEqual(rig.clock.pendingCount, 0, "收尾时撤掉")
        rig.clock.advance(by: .seconds(60))
        XCTAssertEqual(rig.clock.pendingCount, 0)
        await rig.car.shutdown()
    }

    /// 握完手返回的当场，重发邀请和视频配置超时两只握手定时器已同步撤干净，时钟上只剩判活这一只。
    func testConnectLeavesOnlyTheLivenessTimerImmediatelyOnReturn() async throws {
        for round in 0..<40 {
            let rig = try await connect(liveness: .seconds(6))
            XCTAssertEqual(
                rig.clock.pendingCount, 1,
                "第 \(round) 轮握完手返回的当场只应挂着 1 个判活定时器，实际：\(rig.clock.pendingDelays)")
            await rig.session.teardown()
            XCTAssertEqual(rig.clock.pendingCount, 0, "第 \(round) 轮收尾后应撤干净")
            await rig.car.shutdown()
        }
    }
    // MARK: - 进程被冻住再醒来

    private func fields(_ note: DiagnosticNote) -> String {
        note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
    }

    /// App 被系统挂起 8 秒（设备醒着，钟照走），车机这段时间一直在、照常发心跳（它 10 秒才放手）。醒来那一刻
    /// 判活的闹钟晚了 6 秒才响，读到的是「四条口 8 秒没动静」——可车机发来的包都压着还没读。这一下不判：
    /// 等 `Overslept.slack`（1 秒）再评，那时压着的包早读到了，会话还在。记一笔「因为睡过头放过了这一次」。
    /// 改之前：醒来当场判死、整条重连。
    func testWakingUpAfterEightSecondsFrozenDoesNotKillASessionTheCarStillHolds() async throws {
        let rig = try await connect(liveness: .seconds(6))
        try await rig.waitUntilHeardNow("车机的包在到")
        let mark = rig.clock.scheduledCount
        rig.clock.suspendAndWake(for: .seconds(8))
        let rearmed = await rig.clock.newTimer(since: mark, lasting: Overslept.slack)
        XCTAssertTrue(rearmed, "醒来那一下不判，一秒之后再评；钟上 \(rig.clock.pendingDelays)")
        XCTAssertEqual(
            rig.notes.notes(about: "easyconn.liveness.overslept").map(fields),
            ["lateMs=6000 rule=silent silentMillis=8000"], "闹钟排在第 2 秒，第 8 秒才响")
        XCTAssertEqual(rig.notes.notes(about: "easyconn.liveness").count, 0, "没有判")

        try await rig.waitUntilHeardNow("醒来之后车机的包读到了")
        rig.clock.advance(by: Overslept.slack)
        let alive = await rig.isAlive()
        XCTAssertTrue(alive, "满一秒照常评：这一秒里读到过车机的包，会话还在")
        XCTAssertFalse(rig.inputEnded.value)
        await rig.session.teardown()
        await rig.car.shutdown()
    }

    /// 对照：车机其实已经不动了（也没收到它关连接）。醒来那一刻同样不判；满 1 秒还是什么都没读到，判——
    /// 比不睡过头的时候晚这 1 秒，不是再等满 6 秒。
    func testWakingUpToACarThatIsGoneIsCaughtASecondLater() async throws {
        let rig = try await connect(liveness: .seconds(6))
        try await rig.freezeCar()
        let mark = rig.clock.scheduledCount
        rig.clock.suspendAndWake(for: .seconds(8))
        let rearmed = await rig.clock.newTimer(since: mark, lasting: Overslept.slack)
        XCTAssertTrue(rearmed, "醒来那一下不判，一秒之后再评；钟上 \(rig.clock.pendingDelays)")
        rig.clock.advance(by: .milliseconds(999))
        let aliveJustBefore = await rig.isAlive()
        XCTAssertTrue(aliveJustBefore, "差 1 毫秒到一秒：还不判")
        rig.clock.advance(by: .milliseconds(1))
        let inputEnded = rig.inputEnded
        try await waitUntil("满一秒还是没有任何动静：判死") { inputEnded.value }
        XCTAssertEqual(
            rig.notes.notes(about: "easyconn.liveness").map(fields),
            ["rule=silent silentMillis=9000 action=reconnect"])
        await rig.session.teardown()
        await rig.car.shutdown()
    }

    // MARK: - 睡过头时本来要按「某一条通道」判的那两种

    /// 拨到第 `millis` 毫秒（从连上算起），等车机此刻还在发的那一种包落地（记在钟的这个读数上）。
    private func step(_ rig: Rig, to millis: Int64, _ what: String) async throws {
        rig.clock.advance(by: TimeSpan(nanos: millis * 1_000_000 - rig.clock.now().nanos))
        try await rig.waitUntilHeardNow("第 \(millis) 毫秒：\(what)")
    }

    /// 车机不再来拉帧（视频口没动静），控制口的心跳照常。视频口差 0.1 秒到「卡住」的门槛时 App 被冻了
    /// 2.3 秒：醒来那一刻别的口 2.3 秒前还有动静，视频口已经 7.2 秒没动静——本来要按「视频口没动静」判。
    /// 闹钟晚了 2.2 秒，这一下不判，记一笔（记的是哪一条规则、哪一条口）；满 1 秒视频口还是没动静，照判、
    /// 只重建画面。
    func testOversleepingPastAVideoPortThatWentQuietIsNotedWithThatChannel() async throws {
        let rig = try await connect(liveness: .seconds(6))
        let car = rig.car
        // 先让视频口最后一次动静落在第 1 秒整：停掉心跳，这时还在到的只有拉帧请求。分两步拨过去、每一步
        // 等到一个：判活要见过两个拉帧请求才认这条口「会定期有数据」，连上之后到底来过几个看真时间，不靠它。
        car.holdBeats(true)
        try await waitUntil("停发之前的心跳都有了应答", timeoutSeconds: 10) { car.beatsAreSettled }
        try await step(rig, to: 500, "拉帧请求")
        try await step(rig, to: 1000, "拉帧请求")
        car.holdPulls(true)
        try await waitUntil("停拉之前的拉帧请求都有了应答", timeoutSeconds: 10) { car.pullsAreSettled }
        car.holdBeats(false)
        for millis in [2000, 3000, 4000, 5000, 5900] as [Int64] {
            try await step(rig, to: millis, "控制口的心跳")
        }
        XCTAssertEqual(rig.notes.notes(about: "easyconn.liveness").count, 0, "前提：视频口 4.9 秒没动静，还没起嫌疑")

        // 冻 2.3 秒、醒在第 8.2 秒：第 6 秒该发的那个手机心跳醒来时补发，下一个排在第 10 秒，不会抢在
        // 「一秒之后再评」前头——钟上新挂的那只正好是这一秒。
        let mark = rig.clock.scheduledCount
        rig.clock.suspendAndWake(for: .milliseconds(2300))
        let rearmed = await rig.clock.newTimer(since: mark, lasting: Overslept.slack)
        XCTAssertTrue(rearmed, "醒来那一下不判，一秒之后再评；钟上 \(rig.clock.pendingDelays)")
        XCTAssertEqual(
            rig.notes.notes(about: "easyconn.liveness.overslept").map(fields),
            ["lateMs=2200 rule=channel-silent channel=video silentMillis=7200"],
            "闹钟排在第 6 秒（视频口满 5 秒的那一刻），第 8.2 秒才响")
        XCTAssertEqual(rig.notes.notes(about: "easyconn.liveness").count, 0, "没有判")

        try await rig.waitUntilHeardNow("醒来之后控制口的心跳读到了")
        rig.clock.advance(by: Overslept.slack)
        let notes = rig.notes
        try await waitUntil("满一秒视频口还是没动静：照判", timeoutSeconds: 10) {
            notes.notes(about: "easyconn.liveness").count == 1
        }
        XCTAssertEqual(
            rig.notes.notes(about: "easyconn.liveness").map(fields),
            ["rule=channel-silent channel=video silentMillis=8200 action=rebuild-mirror"])
        await rig.session.teardown()
        await rig.car.shutdown()
    }

    /// 控制口的心跳停了，车机照常来拉帧。控制口满 4.4 秒没动静、起了嫌疑、等着 0.25 秒后确认的当口 App 被冻了
    /// 1.3 秒：醒来那一刻视频口 1.3 秒前还有动静（网络是通的），控制口 5.8 秒没动静——本来要按「控制口卡住」
    /// 判。闹钟晚了 1.15 秒，这一下不判，记一笔；满 1 秒控制口还是没动静，照判。
    ///
    /// 四条口里只有控制口和业务口第二条赶得上这一种：门槛加 0.25 秒确认、再加晚的那 1 秒，还得不到 6 秒
    /// （到了 6 秒就按「没动静」判了）。视频口（5 秒）和业务口第一条（5.4 秒）赶不上。
    func testOversleepingPastAControlPortThatStalledIsNotedWithThatChannel() async throws {
        let rig = try await connect(liveness: .seconds(6))
        let car = rig.car
        // 先让控制口最后一次动静落在第 1 秒整：停掉拉帧，这时还在到的只有心跳。分三步拨过去、每一步等到
        // 一个：判活要见过三个心跳才认控制口「会定期有数据」，不靠真时间里来过几个。
        car.holdPulls(true)
        try await waitUntil("停拉之前的拉帧请求都有了应答", timeoutSeconds: 10) { car.pullsAreSettled }
        for millis in [400, 700, 1000] as [Int64] {
            try await step(rig, to: millis, "控制口的心跳")
        }
        car.holdBeats(true)
        try await waitUntil("停发之前的心跳都有了应答", timeoutSeconds: 10) { car.beatsAreSettled }
        car.holdPulls(false)
        // 第 5.4 秒控制口满 4.4 秒没动静：起嫌疑。之后视频口又来过一个包（第 5.5 秒）才谈得上确认。
        for millis in [2000, 3000, 4000, 5000, 5400, 5500] as [Int64] {
            try await step(rig, to: millis, "拉帧请求")
        }
        XCTAssertEqual(rig.notes.notes(about: "easyconn.liveness").count, 0, "前提：还没到确认的时刻")

        let mark = rig.clock.scheduledCount
        rig.clock.suspendAndWake(for: .milliseconds(1300))
        let rearmed = await rig.clock.newTimer(since: mark, lasting: Overslept.slack)
        XCTAssertTrue(rearmed, "醒来那一下不判，一秒之后再评；钟上 \(rig.clock.pendingDelays)")
        XCTAssertEqual(
            rig.notes.notes(about: "easyconn.liveness.overslept").map(fields),
            ["lateMs=1150 rule=channel-stalled channel=control silentMillis=5800"],
            "闹钟排在第 5.65 秒（起嫌疑之后 0.25 秒），第 6.8 秒才响")
        XCTAssertEqual(rig.notes.notes(about: "easyconn.liveness").count, 0, "没有判")

        try await rig.waitUntilHeardNow("醒来之后拉帧请求读到了")
        rig.clock.advance(by: Overslept.slack)
        let notes = rig.notes
        try await waitUntil("满一秒控制口还是没动静：照判", timeoutSeconds: 10) {
            notes.notes(about: "easyconn.liveness").count == 1
        }
        let verdict = try XCTUnwrap(rig.notes.notes(about: "easyconn.liveness").first)
        XCTAssertEqual(verdict["channel"], "control")
        XCTAssertEqual(verdict["silentMillis"], "6800")
        await rig.session.teardown()
        await rig.car.shutdown()
    }

}
