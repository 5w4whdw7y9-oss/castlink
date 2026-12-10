import CarPlayLoopback
import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

/// CarPlay 接收端对关键帧请求的跟进：向手机要了关键帧之后盯着，它没出就再要。
///
/// 记录里没见过手机自己发关键帧（一部手机、32 遍投屏共 10.1 小时），帧很少的段见过（最少约每秒 0.07 帧，之后接着来的是增量帧；
/// 是否因画面不变是推的），整段不发又接着发没见过——所以接收端缺关键帧时主动向手机要。
/// 所以一次请求要是没了下文，等关键帧的那一头（刚打开接收页的观众、刚重连上的车机）就一直黑着。
/// 这里的手机是「要了也不出」的脚本手机（它只在用例叫它发帧时才发），钟是虚拟的：一秒一秒拨过去，
/// 数手机收到几次请求。追的秒数是照参考实现读到的（1 秒一次、连头一次一共 8 次、连上之后第 2 / 5 秒没画面
/// 就要），真手机上没验过。
///
/// 向手机要一次关键帧是件贵的事（它把编码器拆了重建，`KeyframeChaser` 的说明），所以能并的并掉：上一次要的
/// 还没等来时再要的不发；一个关键帧刚到不到一秒又要的，满一秒那一刻补发一次（「一起来的请求」那一条）。
final class CarPlayKeyframeChaseTests: XCTestCase {
    private static let width = 1280
    private static let height = 720

    /// 「到哪一刻为止挂过的闹钟算旧的」：每拨一次钟之前挪到此刻。拨钟之前等的是这个记号之后新挂的那只闹钟
    /// （`VirtualClock.newTimer`），不是钟上碰巧有一只还剩这么久的。
    private final class StepMark: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        var mark: Int {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }

    private struct TimerNeverArmed: Error {}

    private struct Rig {
        let clock = VirtualClock()
        let steps = StepMark()
        let wire = InMemoryFabric()
        let notes = RecordingNotes()
        let source: CarPlayLoopbackSource
        let sink = StagedSink()
        let log = SessionLog()
        let phone: ScriptedCarPlayPhone
        let run: Outcome<Void>

        init() {
            let identities = CarPlayIdentities()
            let source = CarPlayLoopbackSource(
                accessoryID: identities.accessoryID, accessoryLTSK: identities.accessoryLTSK,
                accessoryLTPK: identities.accessoryLTPK,
                knownControllers: [identities.controllerID: identities.controllerLTPK])
            let env = RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: wire, notes: notes)
            let (sink, log) = (self.sink, self.log)
            let peer = sink.peer
            self.source = source
            phone = ScriptedCarPlayPhone(fabric: wire, identities: identities)
            run = Outcome {
                try await SessionCoordinator().run(
                    source: source, sink: sink, peer: peer, env: env, maxReconnects: 0,
                    onEvent: { log.record($0) })
            }
        }

        func ready() async throws {
            let (log, sink) = (self.log, self.sink)
            try await waitUntil("内容源启动、接收端开始监听") { log.count("streaming") == 1 && sink.sessions.count == 1 }
        }

        var session: StagedSession { sink.sessions[0] }

        func call() async throws -> ScriptedCarPlayPhone.Call {
            try await phone.call(
                width: CarPlayKeyframeChaseTests.width, height: CarPlayKeyframeChaseTests.height)
        }

        /// 打通一次并出两帧画面（关键帧 + 增量帧），等它们到了接收端：画面那一路连着、也来过画面了。
        func callWithPicture() async throws -> ScriptedCarPlayPhone.Call {
            let call = try await self.call()
            try await call.sendFrame()
            try await call.sendFrame()
            let session = self.session
            try await waitUntil("开头两帧到了") { session.frames.count == 2 }
            // 画面到了之后，「连上之后一直没画面」的那个定时器要撤掉，下面数定时器时才不会把它算进来。
            try await settled("开头两帧到了之后")
            // 关键帧刚到的那一秒里要的会先不发：把这一秒拨过去，下面各条要的那一次才是当场发的。
            clock.advance(by: .seconds(1))
            return call
        }

        /// 等接收端这一侧没有一秒以内就要到期的定时器（追关键帧的、等第一帧画面的都撤了）。
        func settled(_ what: String, file: StaticString = #filePath, line: UInt = #line) async throws {
            let clock = self.clock
            try await waitUntil("\(what)：盯关键帧的定时器都撤了（挂着的：\(clock.pendingDelays)）", file: file, line: line) {
                !clock.pendingDelays.contains { $0.nanos <= TimeSpan.seconds(5).nanos }
            }
        }

        /// 等上一次这样拨钟之后新挂上的、还有整 `seconds` 秒到期的那个定时器，再把钟拨过这么久。
        func pass(seconds: Int, _ what: String, file: StaticString = #filePath, line: UInt = #line)
            async throws
        {
            let clock = self.clock
            let span = TimeSpan.seconds(Int64(seconds))
            guard await clock.newTimer(since: steps.mark, lasting: span) else {
                XCTFail(
                    "\(what)：没等到新挂的 \(seconds) 秒定时器（挂着的：\(clock.pendingDelays)）", file: file, line: line)
                throw TimerNeverArmed()
            }
            steps.mark = clock.scheduledCount
            clock.advance(by: span)
        }

        /// 等手机收到的关键帧请求正好是这么多次。
        func assertRequests(
            _ call: ScriptedCarPlayPhone.Call, _ expected: Int, _ what: String,
            file: StaticString = #filePath,
            line: UInt = #line
        ) async throws {
            try await waitUntil(
                "\(what)：手机收到 \(expected) 次关键帧请求（此刻 \(call.keyframeRequests) 次）", file: file, line: line
            ) {
                call.keyframeRequests >= expected
            }
            XCTAssertEqual(call.keyframeRequests, expected, what, file: file, line: line)
        }

        /// 过一小会儿（真实时间），手机收到的请求数没有再涨。
        func assertNoMoreRequests(
            _ call: ScriptedCarPlayPhone.Call, _ expected: Int, _ what: String,
            file: StaticString = #filePath,
            line: UInt = #line
        ) async throws {
            try await Task.sleep(nanoseconds: 50_000_000)
            XCTAssertEqual(call.keyframeRequests, expected, what, file: file, line: line)
        }

        func finish(_ what: String, file: StaticString = #filePath, line: UInt = #line) async throws {
            run.cancel()
            await source.stop()
            let run = self.run
            try await waitForWindDown(run, "\(what)：喊停后收尾", file: file, line: line)
            await phone.shutdown()
            XCTAssertEqual(
                clock.pendingCount, 0, "\(what)：喊停之后时间源上还挂着定时器：\(clock.pendingDelays)", file: file,
                line: line)
        }
    }

    // MARK: 要了没下文

    /// 画面连着，要了关键帧而手机不出：每过 1 秒再要一次，连头一次一共要 8 次（参考实现也是 8 次）；
    /// 第 8 次之后再等 1 秒还没有，记一笔、不再要。之后有人再要，从头来。
    func testAnUnansweredRequestIsRepeatedEverySecondEightTimesInAllThenGivenUp() async throws {
        let rig = Rig()
        try await rig.ready()
        let call = try await rig.callWithPicture()
        let base = call.keyframeRequests

        rig.session.requestKeyframe()
        try await rig.assertRequests(call, base + 1, "要的那一次")
        for retry in 1...7 {
            try await rig.pass(seconds: 1, "第 \(retry) 次再要之前")
            try await rig.assertRequests(call, base + 1 + retry, "第 \(retry) 次再要")
        }
        XCTAssertEqual(rig.notes.notes(about: "carplay.receiver.keyframe").count, 0, "还在等最后一次的下文")

        try await rig.pass(seconds: 1, "最后一次之后")
        let notes = rig.notes
        try await waitUntil("记了一笔「没下文」") { notes.notes(about: "carplay.receiver.keyframe").count == 1 }
        let note = try XCTUnwrap(rig.notes.notes(about: "carplay.receiver.keyframe").first)
        XCTAssertEqual(note["outcome"], "unanswered")
        XCTAssertEqual(note["requests"], "8")
        try await rig.settled("不再追之后")
        rig.clock.advance(by: .seconds(30))
        try await rig.assertNoMoreRequests(call, base + 8, "放弃之后不再要")

        // 再有人要：从头来。
        rig.session.requestKeyframe()
        try await rig.assertRequests(call, base + 9, "放弃之后又有人要")
        try await rig.pass(seconds: 1, "重新开始追")
        try await rig.assertRequests(call, base + 10, "重新开始追")
        try await rig.finish("追到一半喊停")
    }

    /// 关键帧一到就不追了：之后钟怎么走都不再要。
    func testTheChaseEndsWhenAKeyframeArrives() async throws {
        let rig = Rig()
        try await rig.ready()
        let call = try await rig.callWithPicture()
        let base = call.keyframeRequests

        rig.session.requestKeyframe()
        try await rig.assertRequests(call, base + 1, "要的那一次")
        try await rig.pass(seconds: 1, "第 1 次再要之前")
        try await rig.assertRequests(call, base + 2, "第 1 次再要")

        // 手机出了关键帧（它记着接收端要过）。
        try await call.sendFrame()
        let session = rig.session
        try await waitUntil("关键帧到了") { session.frames.count == 3 }
        XCTAssertEqual(session.frames.keyflags, [true, false, true])
        try await rig.settled("关键帧到了之后")
        rig.clock.advance(by: .seconds(30))
        try await rig.assertNoMoreRequests(call, base + 2, "关键帧到了之后不再要")
        XCTAssertEqual(rig.notes.notes(about: "carplay.receiver.keyframe").count, 0)

        // 光来增量帧不算：再要一次之后，增量帧到了照样接着追。
        rig.session.requestKeyframe()
        try await rig.assertRequests(call, base + 3, "又要一次")
        call.forgetKeyframeRequest()
        try await call.sendFrame()
        try await waitUntil("增量帧到了") { session.frames.count == 4 }
        XCTAssertEqual(session.frames.keyflags.last, false)
        try await rig.pass(seconds: 1, "只来了增量帧")
        try await rig.assertRequests(call, base + 4, "只来了增量帧：接着追")
        try await rig.finish("关键帧到了就不追")
    }

    // MARK: 一起来的请求

    /// 上一次要的还没等来关键帧：再来的请求不管隔多久都并进那一次，不发——等来的那个关键帧对他们都管用。
    /// 关键帧刚到不到一秒又有人要（比如又一位观众打开了接收页）：先不发，满一秒那一刻补发一次，这一秒里
    /// 再来的并成这一次。
    func testRequestsAreMergedWhileUnansweredAndHeldForASecondRightAfterAKeyframe() async throws {
        let rig = Rig()
        try await rig.ready()
        let call = try await rig.callWithPicture()
        let base = call.keyframeRequests

        rig.session.requestKeyframe()
        rig.session.requestKeyframe()
        rig.session.requestKeyframe()
        try await rig.assertRequests(call, base + 1, "三次一起来")
        try await rig.assertNoMoreRequests(call, base + 1, "三次一起来只发一次")

        rig.clock.advance(by: .milliseconds(600))
        rig.session.requestKeyframe()
        try await rig.assertNoMoreRequests(call, base + 1, "还没等来关键帧：隔了 0.6 秒再要也不发")
        rig.clock.advance(by: .milliseconds(400))
        try await rig.assertRequests(call, base + 2, "满一秒：追着再要的那一次")

        // 关键帧来了；紧接着又来两位观众：先不发，满一秒那一刻两次并成一次发出去。
        try await call.sendFrame()
        let session = rig.session
        try await waitUntil("关键帧到了") { session.frames.count == 3 }
        try await rig.settled("关键帧到了之后")
        let clock = rig.clock
        let beforeAsking = clock.scheduledCount
        rig.session.requestKeyframe()
        let postponed = await clock.newTimer(since: beforeAsking, lasting: .seconds(1))
        XCTAssertTrue(postponed, "挂着等满一秒的那一个（挂着的：\(clock.pendingDelays)）")
        rig.clock.advance(by: .milliseconds(300))
        rig.session.requestKeyframe()
        try await rig.assertNoMoreRequests(call, base + 2, "关键帧刚到不到一秒：两次都先不发")
        rig.clock.advance(by: .milliseconds(700))
        try await rig.assertRequests(call, base + 3, "满一秒：两次并成一次")
        try await rig.assertNoMoreRequests(call, base + 3, "只这一次")

        let asked = rig.notes.notes(about: "carplay.receiver.keyframe.asked").map { $0["how"] }
        XCTAssertEqual(asked, ["sent", "merged", "merged", "merged", "postponed", "merged"])
        try await rig.finish("一起来的请求")
        let totals = try XCTUnwrap(rig.notes.notes(about: "carplay.receiver.keyframe.totals").first)
        XCTAssertEqual(totals["asks"], "6")
        XCTAssertEqual(totals["sent"], "3", "六次请求，手机只被要了三次（其中一次是追着再要的）")
    }

    // MARK: 连上之后一直没画面

    /// 画面那一路连上了，手机却一帧都不发：第 2 秒、第 5 秒各主动要一次，之后不再要。
    func testNoPictureAfterTheVideoComesUpAsksAtTwoAndFiveSeconds() async throws {
        let rig = Rig()
        try await rig.ready()
        let call = try await rig.call()
        let base = call.keyframeRequests
        XCTAssertEqual(call.framesSent, 0)

        try await rig.pass(seconds: 2, "连上之后第 2 秒")
        try await rig.assertRequests(call, base + 1, "第 2 秒还没画面")
        try await rig.pass(seconds: 3, "连上之后第 5 秒")
        try await rig.assertRequests(call, base + 2, "第 5 秒还没画面")
        try await rig.settled("两次都要过之后")
        rig.clock.advance(by: .seconds(30))
        try await rig.assertNoMoreRequests(call, base + 2, "之后不再主动要")
        try await rig.finish("连上之后一直没画面")
    }

    /// 画面那一路连上之后 2 秒之内来了画面：不主动要。
    func testAPictureArrivingInTimeMeansNoUnpromptedRequests() async throws {
        let rig = Rig()
        try await rig.ready()
        let call = try await rig.callWithPicture()
        let base = call.keyframeRequests
        rig.clock.advance(by: .seconds(30))
        try await rig.assertNoMoreRequests(call, base, "来过画面了，不主动要")
        try await rig.finish("按时来了画面")
    }

    // MARK: 画面那一路不在

    /// 手机停了画面（锁屏）时有人要关键帧：发一次、不追——它再起来第一帧本来就是关键帧。
    /// 正追着的时候画面停了，也不追了。
    func testWhileTheVideoIsDownRequestsAreNotChased() async throws {
        let rig = Rig()
        try await rig.ready()
        let call = try await rig.callWithPicture()
        let base = call.keyframeRequests

        // 正追着：画面停了。
        let clock = rig.clock
        let beforeAsking = clock.scheduledCount
        rig.session.requestKeyframe()
        try await rig.assertRequests(call, base + 1, "要的那一次")
        let chasing = await clock.newTimer(since: beforeAsking, lasting: .seconds(1))
        XCTAssertTrue(chasing, "追的定时器挂上了（挂着的：\(clock.pendingDelays)）")
        try await rig.phone.stopVideo(call)
        try await rig.settled("画面停了之后")
        rig.clock.advance(by: .seconds(30))
        try await rig.assertNoMoreRequests(call, base + 1, "画面停了就不追了")

        // 画面停着的时候有人要：发一次，不追。
        rig.session.requestKeyframe()
        try await rig.assertRequests(call, base + 2, "画面停着时要的")
        rig.clock.advance(by: .seconds(30))
        try await rig.assertNoMoreRequests(call, base + 2, "画面停着时不追")

        // 画面重新起来：第一帧是关键帧，不用再要。
        try await rig.phone.startVideoAgain(call, streamID: 4242)
        try await call.sendFrame()
        let session = rig.session
        try await waitUntil("重新起来的第一帧到了") { session.frames.count == 3 }
        XCTAssertEqual(session.frames.keyflags.last, true)
        try await rig.settled("重新起来之后")
        rig.clock.advance(by: .seconds(30))
        try await rig.assertNoMoreRequests(call, base + 2, "重新起来之后不再要")
        try await rig.finish("画面停了又起")
    }
}
