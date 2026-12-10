import CarPlayCrypto
import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CarPlayLoopback

/// `KeyframeChaser` 自己的规矩里，整条链路的场景（`CarPlayKeyframeChaseTests`）摆不准先后的那几样：
/// 画面连接换了一条之后，旧连接晚到的「我走了」「我来过画面」不算数；喊停之后什么都不剩。
/// 命令发到一条记数的连接上（每要一次关键帧是一帧密文），钟是虚拟的。
final class KeyframeChaserTests: XCTestCase {
    private final class Wire: Transport, @unchecked Sendable {
        let incoming = AsyncStream<Data> { _ in }
        private let lock = NSLock()
        private var count = 0

        func send(_ data: Data) async throws { lock.withLock { count += 1 } }
        func close() async {}
        var peerAddress: String? { nil }
        /// 要了几次关键帧。通道挂上来时先发的那一条昼夜（每条通道的开场，`EventBoxTests` 钉着）不算。
        var sent: Int { lock.withLock { max(0, count - 1) } }
    }

    /// 事件通道用的钟：平时照底下那只钟答；`holdNext()` 之后，下一位来问「现在几点」的停在里面，放行了才答。
    /// 事件通道是在自己的 actor 里、命令入队那一下问的，所以停住它 = 有一条命令正在入队、发它的那一位
    /// （盯关键帧的）还没回去——这段工夫里别人进得了盯关键帧的那个 actor。
    private final class HeldClock: TimeSource, @unchecked Sendable {
        private let base: any TimeSource
        private let condition = NSCondition()
        private var armed = false
        private var holding = false
        private var released = false

        init(_ base: any TimeSource) { self.base = base }

        func holdNext() {
            condition.lock()
            armed = true
            released = false
            condition.unlock()
        }

        var isHolding: Bool {
            condition.lock()
            defer { condition.unlock() }
            return holding
        }

        func release() {
            condition.lock()
            released = true
            condition.broadcast()
            condition.unlock()
        }

        func now() -> Instant {
            condition.lock()
            if armed {
                armed = false
                holding = true
                while !released { condition.wait() }
                holding = false
            }
            condition.unlock()
            return base.now()
        }

        func schedule(after: TimeSpan, _ work: @escaping @Sendable () -> Void) -> any CancelToken {
            base.schedule(after: after, work)
        }
    }

    private final class Mark: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func set() { lock.withLock { value = true } }
        var isSet: Bool { lock.withLock { value } }
    }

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

    private struct Stage {
        let clock = VirtualClock()
        let steps = StepMark()
        let wire = Wire()
        let notes = RecordingNotes()
        let events = EventBox()
        /// 事件通道拿的钟：就是 `clock`，多一个能把正在入队的命令停住的闸。
        let eventClock: HeldClock
        let chaser: KeyframeChaser

        init() async {
            let key = Data((0..<32).map { UInt8($0) })
            eventClock = HeldClock(clock)
            await events.setClock(eventClock)
            await events.attach(transport: wire, cipher: HAPSecureSession(sendKey: key, recvKey: key))
            chaser = KeyframeChaser(clock: clock, events: events, notes: notes)
        }

        /// 等手机那头收到的请求正好是这么多次。
        func assertAsked(_ expected: Int, _ what: String, file: StaticString = #filePath, line: UInt = #line)
            async throws
        {
            let wire = self.wire
            try await waitUntil("\(what)：要了 \(expected) 次（此刻 \(wire.sent) 次）", file: file, line: line) {
                wire.sent >= expected
            }
            XCTAssertEqual(wire.sent, expected, what, file: file, line: line)
        }

        /// 等上一次这样拨钟之后新挂上的、还剩 `span` 的那只定时器，再把钟拨过去。
        func pass(_ span: TimeSpan, _ what: String, file: StaticString = #filePath, line: UInt = #line)
            async throws
        {
            let clock = self.clock
            guard await clock.newTimer(since: steps.mark, lasting: span) else {
                XCTFail("\(what)：没等到新挂的 \(span) 定时器（挂着的：\(clock.pendingDelays)）", file: file, line: line)
                throw TimerNeverArmed()
            }
            steps.mark = clock.scheduledCount
            clock.advance(by: span)
        }

        /// 等时间源上一个定时器都不剩。
        func assertIdle(_ what: String, file: StaticString = #filePath, line: UInt = #line) async throws {
            let clock = self.clock
            try await waitUntil("\(what)：不剩定时器（挂着的：\(clock.pendingDelays)）", file: file, line: line) {
                clock.pendingCount == 0
            }
        }

        /// 钟再怎么走、过一小会儿（真实时间），请求数都不再涨。
        func assertQuiet(_ expected: Int, _ what: String, file: StaticString = #filePath, line: UInt = #line)
            async throws
        {
            clock.advance(by: .seconds(60))
            try await Task.sleep(nanoseconds: 30_000_000)
            XCTAssertEqual(wire.sent, expected, what, file: file, line: line)
        }
    }

    /// 画面连接换了一条（同一通里重新起）：旧连接晚到的「我走了」不撤新连接的定时器——新连接一直没画面的话，
    /// 第 2 秒照样要。
    func testAnOldConnectionLeavingLateDoesNotStopTheWatchOnTheNewOne() async throws {
        let stage = await Stage()
        await stage.chaser.videoStarted(1)
        await stage.chaser.videoStarted(2)
        await stage.chaser.videoStopped(1)
        try await stage.pass(.seconds(2), "新连接连上之后第 2 秒")
        try await stage.assertAsked(1, "新连接没画面：照样要")
        try await stage.pass(.seconds(3), "第 5 秒")
        try await stage.assertAsked(2, "第 5 秒再要一次")

        // 新连接自己走了：不再盯。（刚主动要过、还没等来关键帧，一秒之内有人要是并进那一次、不再发的：先拨过去。）
        stage.clock.advance(by: .seconds(1))
        await stage.chaser.request()
        try await stage.assertAsked(3, "有人要")
        await stage.chaser.videoStopped(2)
        try await stage.assertIdle("新连接走了之后")
        try await stage.assertQuiet(3, "画面不在了，不追")
    }

    /// 两条画面连接各在各的任务里来报「坐上了」，先后没有保证：被顶掉的那条报得比顶掉它的那条还晚。晚到的
    /// 不算数——它随后那一声「走了」清不掉正坐着的那条：新连接一直没画面，第 2 秒照样催；有人要关键帧，照样追。
    func testAnOldConnectionReportingInLateDoesNotTakeOverFromTheNewOne() async throws {
        let stage = await Stage()
        await stage.chaser.videoStarted(2)
        await stage.chaser.videoStarted(1)
        await stage.chaser.videoStopped(1)
        let clock = stage.clock
        try await waitUntil("盯着新连接第一帧的定时器挂着（挂着的：\(clock.pendingDelays)）") {
            clock.pendingDelays == [.seconds(2)]
        }
        try await stage.pass(.seconds(2), "新连接连上之后第 2 秒")
        try await stage.assertAsked(1, "新连接没画面：照样要")

        // 旧连接晚到的画面不算在新连接头上；新连接来了画面之后有人要关键帧：画面那一路连着，追。
        await stage.chaser.pictureArrived(1, keyframe: true)
        await stage.chaser.pictureArrived(2, keyframe: false)
        try await stage.assertIdle("新连接来了画面")
        stage.clock.advance(by: .seconds(1))
        await stage.chaser.request()
        try await stage.assertAsked(2, "有人要")
        let chasing = await stage.chaser.isChasing
        XCTAssertTrue(chasing, "画面那一路连着：追")
        try await stage.pass(.seconds(1), "没来关键帧")
        try await stage.assertAsked(3, "追着再要")
        await stage.chaser.stop()
    }

    /// 一阵乱来：好几个任务同时要关键帧，夹着画面到达、画面连接换一条、钟往前走。不管怎么交错，在追的始终
    /// 只有一个、由喊停管着：喊停返回之后时间源上一个定时器都不剩（多出一个没人管的追的任务，就会留下它的）。
    func testHammeringRequestsWhileVideoComesAndGoesLeavesNoOrphanedChase() async throws {
        for round in 0..<120 {
            let stage = await Stage()
            let (chaser, clock) = (stage.chaser, stage.clock)
            await chaser.videoStarted(1)
            await withTaskGroup(of: Void.self) { group in
                for index in 0..<10 {
                    group.addTask {
                        switch (round &* 7 &+ index) % 5 {
                        case 0:
                            await chaser.request()
                        case 1:
                            clock.advance(by: .milliseconds(300))
                            await chaser.request()
                        case 2:
                            await chaser.pictureArrived(1 + index / 5, keyframe: index % 2 == 0)
                        case 3:
                            clock.advance(by: .seconds(1))
                            await chaser.request()
                        default:
                            await chaser.videoStarted(2 + index)
                            await chaser.request()
                        }
                    }
                }
            }
            await chaser.stop()
            // 没人管的任务可能还没走到挂定时器那一步：给它一点真实时间。
            try await Task.sleep(nanoseconds: 2_000_000)
            XCTAssertEqual(clock.pendingCount, 0, "第 \(round) 轮：喊停之后还挂着定时器 \(clock.pendingDelays)")
            if clock.pendingCount != 0 { break }
        }
    }

    /// 「来过画面了没有」是每条画面连接各算各的：上一条来过画面，换了一条之后一直没画面，第 2 秒照样要。
    func testEachVideoConnectionIsWatchedForItsOwnFirstPicture() async throws {
        let stage = await Stage()
        await stage.chaser.videoStarted(1)
        await stage.chaser.pictureArrived(1, keyframe: true)
        try await stage.assertIdle("第一条来过画面了")
        await stage.chaser.videoStarted(2)
        try await stage.pass(.seconds(2), "换了一条之后第 2 秒")
        try await stage.assertAsked(1, "新的这一条还没画面：要")
        await stage.chaser.stop()
    }

    /// 旧连接晚到的「来过画面了」「来了关键帧」不算在新连接头上：新连接没画面照样要，追着的照样追。
    func testAPictureFromAnOldConnectionDoesNotCountForTheNewOne() async throws {
        let stage = await Stage()
        await stage.chaser.videoStarted(1)
        await stage.chaser.videoStarted(2)
        await stage.chaser.pictureArrived(1, keyframe: true)
        try await stage.pass(.seconds(2), "新连接连上之后第 2 秒")
        try await stage.assertAsked(1, "旧连接的画面不算数：照样要")

        await stage.chaser.pictureArrived(2, keyframe: false)
        try await stage.assertIdle("新连接来了画面：不用再等第 5 秒")
        stage.clock.advance(by: .seconds(1))
        await stage.chaser.request()
        try await stage.assertAsked(2, "有人要")
        await stage.chaser.pictureArrived(1, keyframe: true)
        try await stage.pass(.seconds(1), "旧连接的关键帧不算数")
        try await stage.assertAsked(3, "照样追")
        await stage.chaser.pictureArrived(2, keyframe: true)
        try await stage.assertIdle("新连接的关键帧到了")
        try await stage.assertQuiet(3, "不追了")
    }

    /// 正追着的时候画面连接换了一条：不追了（新连接开头就是关键帧）；新连接的增量帧只撤「等第一帧」的定时器，
    /// 不算有人要的那个关键帧来了。
    func testANewVideoConnectionDropsTheChaseAndADeltaDoesNotAnswerARequest() async throws {
        let stage = await Stage()
        await stage.chaser.videoStarted(1)
        await stage.chaser.pictureArrived(1, keyframe: true)
        // 关键帧刚到的那一秒里要的会先不发（见下面「刚到不到一秒」那几条）：拨过去再要。
        stage.clock.advance(by: .seconds(1))
        await stage.chaser.request()
        try await stage.assertAsked(1, "有人要")
        let chasing = await stage.chaser.isChasing
        XCTAssertTrue(chasing)

        await stage.chaser.videoStarted(2)
        let dropped = await stage.chaser.isChasing
        XCTAssertFalse(dropped, "换了画面连接：不追了")
        await stage.chaser.pictureArrived(2, keyframe: false)
        try await stage.assertIdle("新连接来了画面")
        try await stage.assertQuiet(1, "没人在追")

        // 增量帧不算数：要过之后只来增量帧，接着追。
        await stage.chaser.request()
        try await stage.assertAsked(2, "又有人要")
        await stage.chaser.pictureArrived(2, keyframe: false)
        try await stage.pass(.seconds(1), "只来了增量帧")
        try await stage.assertAsked(3, "接着追")
        await stage.chaser.stop()
    }

    /// 上一次要的还没等来关键帧：再有人要（不管隔了多久）都并进那一次，不发、也不另起一个来追——
    /// 再要的节奏还是从头一次算起的一秒一次。手机每被要一次就把编码器拆了重建，一个关键帧够所有等着的人用。
    func testRequestsWhileOneIsUnansweredAreMergedIntoItAndChasedByTheOneChase() async throws {
        let stage = await Stage()
        await stage.chaser.videoStarted(1)
        await stage.chaser.pictureArrived(1, keyframe: true)
        try await stage.assertIdle("来过关键帧了")
        stage.clock.advance(by: .seconds(1))

        await stage.chaser.request()
        try await stage.assertAsked(1, "头一次要")
        let clock = stage.clock
        try await waitUntil("追的定时器挂上了") { clock.pendingDelays == [.seconds(1)] }
        for wait in [100, 200, 600] as [Int64] {
            clock.advance(by: .milliseconds(wait))
            await stage.chaser.request()
        }
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(stage.wire.sent, 1, "还没等来关键帧：后面三次都不发")
        XCTAssertEqual(clock.pendingDelays, [.milliseconds(100)], "还是原来那一个在追")

        clock.advance(by: .milliseconds(100))
        try await stage.assertAsked(2, "头一次要过之后满一秒：追着再要")
        try await waitUntil("接着追：下一次在一秒之后") { clock.pendingDelays == [.seconds(1)] }
        clock.advance(by: .milliseconds(999))
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(stage.wire.sent, 2, "差一毫秒不到一秒：不要")
        clock.advance(by: .milliseconds(1))
        try await stage.assertAsked(3, "满一秒")
        let asked = stage.notes.notes(about: "carplay.receiver.keyframe.asked")
        XCTAssertEqual(asked.map { $0["n"] }, ["1", "2", "3", "4"])
        XCTAssertEqual(asked.map { $0["how"] }, ["sent", "merged", "merged", "merged"])
        await stage.chaser.stop()
        let totals = try XCTUnwrap(stage.notes.notes(about: "carplay.receiver.keyframe.totals").first)
        XCTAssertEqual(
            totals.fields.map { "\($0.name)=\($0.value)" },
            [
                "asks=4", "early=0", "merged=3", "postponed=0", "sent=3", "retries=2", "unprompted=0",
                "streams=1", "keyframes=1",
            ])
    }

    /// 一个关键帧刚到不到一秒又有人要：先不发，满一秒那一刻补发一次；这一秒里再来的并成这一次。不是丢掉——
    /// 刚连上的观众手里没有前面那个关键帧，不要的话它会一直黑着。补发之后照样有人追。
    func testARequestRightAfterAKeyframeGoesOutOnceTheSecondIsUpAndSeveralBecomeOne() async throws {
        let stage = await Stage()
        let clock = stage.clock
        await stage.chaser.videoStarted(1)
        await stage.chaser.pictureArrived(1, keyframe: true, bytes: 105_000)
        try await stage.assertIdle("来过关键帧了")

        clock.advance(by: .milliseconds(300))
        await stage.chaser.request()
        try await waitUntil("挂着等满一秒的那一个（挂着的：\(clock.pendingDelays)）") {
            clock.pendingDelays == [.milliseconds(700)]
        }
        clock.advance(by: .milliseconds(200))
        await stage.chaser.request()
        await stage.chaser.request()
        XCTAssertEqual(clock.pendingDelays, [.milliseconds(500)], "又来两次：还是那一个定时器")
        clock.advance(by: .milliseconds(499))
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(stage.wire.sent, 0, "差一毫秒不到一秒：一条都没发")
        clock.advance(by: .milliseconds(1))
        try await stage.assertAsked(1, "满一秒：三次并成一次发出去")
        let chasing = await stage.chaser.isChasing
        XCTAssertTrue(chasing, "补发的那一次照样有人追")
        try await stage.pass(.seconds(1), "没来关键帧")
        try await stage.assertAsked(2, "追着再要")

        clock.advance(by: .milliseconds(80))
        await stage.chaser.pictureArrived(1, keyframe: true, bytes: 98_000)
        try await stage.assertIdle("关键帧到了")
        XCTAssertEqual(
            stage.notes.notes(about: "carplay.receiver.keyframe.asked").map { $0["how"] },
            ["postponed", "merged", "merged"])
        // 之后没人要、自己又来一个。
        clock.advance(by: .seconds(3))
        await stage.chaser.pictureArrived(1, keyframe: true, bytes: 101_000)
        // 每个关键帧到的时候记一笔：多大；是要来的那一个的话，离（最近一次）要过了多久——自己来的不写。
        XCTAssertEqual(
            stage.notes.notes(about: "carplay.receiver.keyframe.arrived").map {
                $0.fields.map { "\($0.name)=\($0.value)" }
            },
            [["n=1", "bytes=105000"], ["n=2", "bytes=98000", "afterMs=80"], ["n=3", "bytes=101000"]])
        await stage.chaser.stop()
    }

    /// 刚到满一秒：马上发，不用等。
    func testARequestAFullSecondAfterTheLastKeyframeGoesOutAtOnce() async throws {
        let stage = await Stage()
        await stage.chaser.videoStarted(1)
        await stage.chaser.pictureArrived(1, keyframe: true)
        stage.clock.advance(by: .seconds(1))
        await stage.chaser.request()
        try await stage.assertAsked(1, "满一秒了：当场发")
        let asked = stage.notes.notes(about: "carplay.receiver.keyframe.asked")
        XCTAssertEqual(asked.map { $0["how"] }, ["sent"])
        await stage.chaser.stop()
    }

    /// 等着补发的那一会儿里关键帧自己来了（画面那一路重新起了、别处要来的）：要的人已经拿到，不用发了。
    /// 画面连接换了一条也一样；喊停之后更不发。
    func testAPostponedRequestIsDroppedWhenAKeyframeComesByItselfOrTheVideoChanges() async throws {
        // 关键帧自己来了。
        var stage = await Stage()
        await stage.chaser.videoStarted(1)
        await stage.chaser.pictureArrived(1, keyframe: true)
        stage.clock.advance(by: .milliseconds(300))
        await stage.chaser.request()
        let waiting = stage.clock
        try await waitUntil("挂着等满一秒的那一个") { waiting.pendingDelays == [.milliseconds(700)] }
        stage.clock.advance(by: .milliseconds(300))
        await stage.chaser.pictureArrived(1, keyframe: true)
        try await stage.assertIdle("关键帧自己来了：不等了")
        try await stage.assertQuiet(0, "一条都不发")
        // 这个关键帧之后不到一秒又有人要：从它算起重新等满一秒。
        await stage.chaser.stop()

        // 画面连接换了一条：新的这一路第一帧本来就是关键帧。只剩盯新连接第一帧的那个定时器。
        stage = await Stage()
        await stage.chaser.videoStarted(1)
        await stage.chaser.pictureArrived(1, keyframe: true)
        stage.clock.advance(by: .milliseconds(300))
        await stage.chaser.request()
        await stage.chaser.videoStarted(2)
        let clock = stage.clock
        try await waitUntil("只剩盯新连接第一帧的定时器（挂着的：\(clock.pendingDelays)）") {
            clock.pendingDelays == [.seconds(2)]
        }
        await stage.chaser.pictureArrived(2, keyframe: true)
        try await stage.assertIdle("新连接的第一帧到了")
        try await stage.assertQuiet(0, "先没发的那一次不补了")
        await stage.chaser.stop()

        // 喊停。
        stage = await Stage()
        await stage.chaser.videoStarted(1)
        await stage.chaser.pictureArrived(1, keyframe: true)
        stage.clock.advance(by: .milliseconds(300))
        await stage.chaser.request()
        await stage.chaser.stop()
        try await stage.assertIdle("喊停之后")
        try await stage.assertQuiet(0, "不补")
    }

    /// 发请求的那一下（进事件通道排队）还没回来，关键帧已经到了：回来之后不追。追了的话一秒后白白再要一次，
    /// 手机为它把编码器重建一遍。
    func testAKeyframeLandingWhileTheRequestIsBeingQueuedMeansNoChase() async throws {
        let stage = await Stage()
        let (chaser, held) = (stage.chaser, stage.eventClock)
        await chaser.videoStarted(1)
        await chaser.pictureArrived(1, keyframe: false)
        try await stage.assertIdle("来过画面了")

        held.holdNext()
        let asking = Task { await chaser.request() }
        try await waitUntil("请求正在进事件通道排队") { held.isHolding }
        // 发请求的那一位停在事件通道里，盯关键帧的这个 actor 空着：关键帧这时候到。
        await chaser.pictureArrived(1, keyframe: true)
        held.release()
        await asking.value

        try await stage.assertAsked(1, "那一条照样发出去了")
        let chasing = await chaser.isChasing
        XCTAssertFalse(chasing, "关键帧已经到了：不追")
        try await stage.assertIdle("没有追的定时器")
        try await stage.assertQuiet(1, "一秒后不再要")
        await chaser.stop()
    }

    /// 补发的那一次也一样：发到一半关键帧自己来了，发完不追。
    func testAKeyframeLandingWhileThePostponedRequestIsBeingQueuedMeansNoChase() async throws {
        let stage = await Stage()
        let (chaser, clock, held) = (stage.chaser, stage.clock, stage.eventClock)
        await chaser.videoStarted(1)
        await chaser.pictureArrived(1, keyframe: true)
        clock.advance(by: .milliseconds(300))
        await chaser.request()
        try await waitUntil("挂着等满一秒的那一个") { clock.pendingDelays == [.milliseconds(700)] }

        held.holdNext()
        clock.advance(by: .milliseconds(700))
        try await waitUntil("补发的那一条正在进事件通道排队") { held.isHolding }
        await chaser.pictureArrived(1, keyframe: true)
        // 这个关键帧之后不到一秒又有人要：另挂一次等着补发的，发到一半的那一次回来时不能把它摘掉。
        clock.advance(by: .milliseconds(400))
        await chaser.request()
        held.release()
        try await stage.assertAsked(1, "发到一半的那一条照样发出去了")
        let chasing = await chaser.isChasing
        XCTAssertFalse(chasing, "关键帧已经到了：不追")
        try await waitUntil("后来那一次还挂着等满一秒（挂着的：\(clock.pendingDelays)）") {
            clock.pendingDelays == [.milliseconds(600)]
        }
        // 再来一次：并进后来挂的那一次。（发到一半的那一次回来时把它摘了的话，这里会另挂一次，到点发两条。）
        clock.advance(by: .milliseconds(100))
        await chaser.request()
        XCTAssertEqual(clock.pendingDelays, [.milliseconds(500)], "还是那一个定时器")
        clock.advance(by: .milliseconds(500))
        try await stage.assertAsked(2, "后来那一次到点补发，只发一条")
        XCTAssertEqual(
            stage.notes.notes(about: "carplay.receiver.keyframe.asked").map { $0["how"] },
            ["postponed", "postponed", "merged"])
        await chaser.stop()
    }

    /// 补发的那一次正发到一半（在进事件通道排队）时喊停：喊停等它走完才返回——返回之后不能还有它的人在外面跑。
    func testStopWaitsForAPostponedRequestThatIsHalfwayOut() async throws {
        let stage = await Stage()
        let (chaser, clock, held) = (stage.chaser, stage.clock, stage.eventClock)
        await chaser.videoStarted(1)
        await chaser.pictureArrived(1, keyframe: true)
        clock.advance(by: .milliseconds(300))
        await chaser.request()
        try await waitUntil("挂着等满一秒的那一个") { clock.pendingDelays == [.milliseconds(700)] }

        held.holdNext()
        clock.advance(by: .milliseconds(700))
        try await waitUntil("补发的那一条正在进事件通道排队") { held.isHolding }
        let returned = Mark()
        let stopping = Task {
            await chaser.stop()
            returned.set()
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(returned.isSet, "补发的那一次还没走完：喊停不能先返回")
        held.release()
        await stopping.value
        try await stage.assertIdle("喊停之后")
        try await stage.assertQuiet(1, "发到一半的那一条发出去了；喊停了，不追")
    }

    /// 等着补发的那一会儿里画面那一路走了（锁屏、手机停了画面）：到点照发，不追。画面不在的时候有人要本来
    /// 就是照发的；「它走了」和「有人要」哪个先到没有保证，两种先后得是一个结果（撑开空当跑的时候，先要、后
    /// 走的那一种把这一次要丢了）。
    func testAPostponedRequestStillGoesOutAfterTheVideoGoesAwayAndIsNotChased() async throws {
        // 先有人要，画面后走。
        var stage = await Stage()
        await stage.chaser.videoStarted(1)
        await stage.chaser.pictureArrived(1, keyframe: true)
        stage.clock.advance(by: .milliseconds(300))
        await stage.chaser.request()
        await stage.chaser.videoStopped(1)
        try await stage.pass(.milliseconds(700), "满一秒")
        try await stage.assertAsked(1, "画面走了，那一次照发")
        try await stage.assertIdle("画面不在：不追")
        try await stage.assertQuiet(1, "不追")
        await stage.chaser.stop()

        // 画面先走，后有人要：一样。
        stage = await Stage()
        await stage.chaser.videoStarted(1)
        await stage.chaser.pictureArrived(1, keyframe: true)
        stage.clock.advance(by: .milliseconds(300))
        await stage.chaser.videoStopped(1)
        await stage.chaser.request()
        try await stage.pass(.milliseconds(700), "满一秒")
        try await stage.assertAsked(1, "画面不在时要的，照发")
        try await stage.assertIdle("画面不在：不追")
        try await stage.assertQuiet(1, "不追")
        XCTAssertEqual(
            stage.notes.notes(about: "carplay.receiver.keyframe.asked").map { $0["how"] }, ["postponed"])
        await stage.chaser.stop()
    }

    /// 「怎么处置的」只记头 40 笔，多出来的靠喊停时的总数。
    func testOnlyTheFirstFortyAsksAreNotedOneByOne() async throws {
        let stage = await Stage()
        await stage.chaser.videoStarted(1)
        await stage.chaser.pictureArrived(1, keyframe: true)
        stage.clock.advance(by: .seconds(1))
        for _ in 0..<45 { await stage.chaser.request() }
        try await stage.assertAsked(1, "头一次发了，后面的都并进去")
        XCTAssertEqual(stage.notes.notes(about: "carplay.receiver.keyframe.asked").count, 40)
        await stage.chaser.stop()
        let totals = try XCTUnwrap(stage.notes.notes(about: "carplay.receiver.keyframe.totals").first)
        XCTAssertEqual(totals["asks"], "45")
        XCTAssertEqual(totals["merged"], "44")
        await stage.chaser.stop()
        XCTAssertEqual(stage.notes.notes(about: "carplay.receiver.keyframe.totals").count, 1, "总数只记一次")
    }

    /// 画面不在的时候要过一次（没人追）；画面起来了、四分之一秒之内又有人要：不再发一遍，但这回追上。
    func testARequestMadeWhileTheVideoWasDownIsChasedOnceTheVideoIsUp() async throws {
        let stage = await Stage()
        await stage.chaser.request()
        try await stage.assertAsked(1, "画面不在时要的：发一次")
        try await stage.assertIdle("画面不在：没人追")

        await stage.chaser.videoStarted(1)
        await stage.chaser.pictureArrived(1, keyframe: false)
        try await stage.assertIdle("来了画面（不是关键帧）")
        await stage.chaser.request()
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(stage.wire.sent, 1, "刚要过、还没等来关键帧：不再发一遍")
        try await stage.pass(.seconds(1), "但这回有人追")
        try await stage.assertAsked(2, "追上了")
        await stage.chaser.stop()
        // 头一次是画面还没起来过时要的：单记一种，不算进「向手机发了几条」；追着再要的那一条算。
        let asked = stage.notes.notes(about: "carplay.receiver.keyframe.asked")
        XCTAssertEqual(asked.map { $0["how"] }, ["early", "merged"])
        let totals = try XCTUnwrap(stage.notes.notes(about: "carplay.receiver.keyframe.totals").first)
        XCTAssertEqual(
            totals.fields.map { "\($0.name)=\($0.value)" },
            [
                "asks=2", "early=1", "merged=1", "postponed=0", "sent=1", "retries=1", "unprompted=0",
                "streams=1", "keyframes=0",
            ])
    }

    /// 画面那一路一次都没起来过的时候有人要（开投时车机比手机的车载界面先连上，真手机上平常每一遍都这样）：
    /// 命令照发，记成 early、不算进「向手机发了几条」；随后开流的第一帧不写 afterMs——它不是要来的，那个数
    /// 读记录的人是拿来当「手机多久应」的（真手机的记录里这种写着 afterMs=802，要来的是 65 / 83）。
    /// 之后画面在的时候要的照旧是 sent、等来的关键帧带 afterMs；画面起来过又没了的时候要的也还是 sent
    /// （事件通道还连着，是真发了）。被顶掉的旧连接晚到的那一声「坐上了」不算画面又起了一回。
    func testAskingBeforeThePictureEverStartedIsNotedApartAndTheOpeningKeyframeIsNotItsAnswer() async throws {
        let stage = await Stage()
        let clock = stage.clock
        await stage.chaser.request()
        try await stage.assertAsked(1, "画面还没起来过时要的：命令照发")
        clock.advance(by: .milliseconds(802))
        await stage.chaser.videoStarted(2)
        await stage.chaser.videoStarted(1)
        await stage.chaser.pictureArrived(2, keyframe: true, bytes: 4_322)
        try await stage.assertIdle("开流的第一帧到了")

        clock.advance(by: .seconds(2))
        await stage.chaser.request()
        try await stage.assertAsked(2, "画面在的时候要的")
        clock.advance(by: .milliseconds(65))
        await stage.chaser.pictureArrived(2, keyframe: true, bytes: 52_864)
        try await stage.assertIdle("要来的关键帧到了")

        clock.advance(by: .seconds(2))
        await stage.chaser.videoStopped(2)
        await stage.chaser.request()
        try await stage.assertAsked(3, "画面起来过、又没了的时候要的")
        XCTAssertEqual(
            stage.notes.notes(about: "carplay.receiver.keyframe.asked").map { $0["how"] },
            ["early", "sent", "sent"])
        XCTAssertEqual(
            stage.notes.notes(about: "carplay.receiver.keyframe.arrived").map {
                $0.fields.map { "\($0.name)=\($0.value)" }
            },
            [["n=1", "bytes=4322"], ["n=2", "bytes=52864", "afterMs=65"]])
        await stage.chaser.stop()
        let totals = try XCTUnwrap(stage.notes.notes(about: "carplay.receiver.keyframe.totals").first)
        XCTAssertEqual(
            totals.fields.map { "\($0.name)=\($0.value)" },
            [
                "asks=3", "early=1", "merged=0", "postponed=0", "sent=2", "retries=0", "unprompted=0",
                "streams=1", "keyframes=2",
            ])
    }

    /// 喊停：追着的、等第一帧的都撤掉，时间源上不留定时器；之后再来的一概不理。
    func testStopLeavesNoTimersAndIgnoresWhatComesLater() async throws {
        let stage = await Stage()
        await stage.chaser.videoStarted(1)
        await stage.chaser.request()
        try await stage.assertAsked(1, "有人要")
        let clock = stage.clock
        try await waitUntil("追的和等第一帧的定时器都挂着") { clock.pendingCount == 2 }

        await stage.chaser.stop()
        XCTAssertEqual(stage.clock.pendingCount, 0, "喊停返回时定时器已经撤了：\(stage.clock.pendingDelays)")
        // 钟先拨过「刚要过」的那四分之一秒：这时再来的请求，没喊停的话是要发出去、要追的。
        stage.clock.advance(by: .seconds(1))
        await stage.chaser.request()
        await stage.chaser.videoStarted(2)
        await stage.chaser.request()
        await stage.chaser.pictureArrived(2, keyframe: false)
        let chasing = await stage.chaser.isChasing
        XCTAssertFalse(chasing, "喊停之后不追")
        try await stage.assertQuiet(1, "喊停之后不再要")
        XCTAssertEqual(stage.clock.pendingCount, 0, "喊停之后不再挂定时器：\(stage.clock.pendingDelays)")
        await stage.chaser.stop()
    }
}
