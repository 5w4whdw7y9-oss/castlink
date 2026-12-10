import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

/// 手机上的预览直接操作：预览送来的触摸和接收端（车机屏）的触摸进同一条回注队列，同一时刻只让一头操作。
///
/// 台子和 `SessionTouchReleaseTests` 是同一套：照脚本出帧的内容源（记下回注给它的每一个事件）、由用例摆布的
/// 接收端会话（替车机发输入事件、让下一帧断掉）。
final class SessionPreviewTouchTests: XCTestCase {
    private final class Outcomes: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [PreviewTouchOutcome] = []
        var list: [PreviewTouchOutcome] { lock.withLock { all } }
        func add(_ outcome: PreviewTouchOutcome) { lock.withLock { all.append(outcome) } }
    }

    private struct Rig {
        let world = FaultWorld()
        let source = ScriptedSource()
        let sink = PuppetSink()
        let log = SessionLog()
        let coordinator = SessionCoordinator()
        /// 编排器每报一声「出画面了」，就在那一声里当场从预览送一下按下再抬起：各落到了哪里。
        let sentAsStreamingWasReported = Outcomes()
        let run: Outcome<Void>

        init(holdingTheFirstConnect: Bool = false, touchingAsStreamingIsReported: Bool = false) {
            if holdingTheFirstConnect { sink.holdConnects() }
            let (source, sink, log, env) = (self.source, self.sink, self.log, world.env)
            let (coordinator, early) = (self.coordinator, sentAsStreamingWasReported)
            let peer = sink.peer
            run = Outcome {
                try await coordinator.run(
                    source: source, sink: sink, peer: peer, env: env, maxReconnects: 3,
                    backoff: .milliseconds(2),
                    onEvent: { event in
                        if touchingAsStreamingIsReported, case .streaming = event {
                            for phase in [TouchEvent.Phase.began, .ended] {
                                let touch = TouchEvent(
                                    phase: phase, point: NormalizedPoint(x: 0.9, y: 0.9), pointerID: 0)
                                early.add(coordinator.previewTouch(touch))
                            }
                        }
                        log.record(event)
                    })
            }
        }

        func streaming(_ sessions: Int = 1) async throws {
            let (log, sink) = (self.log, self.sink)
            try await waitUntil("第 \(sessions) 条会话开始推流") {
                log.count("streaming") >= sessions && sink.sessions.count >= sessions
            }
        }

        /// 让第 `index` 条会话在下一帧上断掉，等编排器把它拆了。
        func breakSession(_ index: Int) async throws {
            let session = sink.sessions[index]
            session.breakOnNextSend()
            source.emitVideo()
            try await waitUntil("会话 \(index) 被拆掉") { session.isTornDown }
        }

        /// 预览送一下触摸。
        @discardableResult
        func preview(_ phase: TouchEvent.Phase, slot: Int = 0, x: Double, y: Double) -> PreviewTouchOutcome {
            coordinator.previewTouch(
                TouchEvent(phase: phase, point: NormalizedPoint(x: x, y: y), pointerID: slot))
        }

        /// 第 `index` 条会话此前发的输入事件编排器都看过了：再让它发一个不是触摸的（总会转给内容源），等它到。
        /// 「车机的触摸没转」只能这样等——没转的那几下在内容源那里什么都看不到。
        func receiverWasHeard(_ index: Int) async throws {
            let (source, mark) = (self.source, InputEvent.key(KeyEvent(.menu)))
            let before = source.inputs.filter { $0 == mark }.count
            sink.sessions[index].say(mark)
            try await waitUntil("会话 \(index) 发的第 \(before + 1) 个记号到了内容源") {
                source.inputs.filter { $0 == mark }.count == before + 1
            }
        }

        func end() async {
            run.cancel()
            await source.stop()
        }

        /// 「谁在操作」那几笔记录，写成 `blocked from=receiver n=1`（主题去掉前面的 `session.touch.`）。
        var touchNotes: [String] {
            world.notes.notes.compactMap { note -> String? in
                guard note.topic.hasPrefix("session.touch.") else { return nil }
                let fields = note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
                return note.topic.dropFirst("session.touch.".count) + " " + fields
            }
        }
    }

    func testAPreviewTouchReachesTheSourceInTheOrderItWasSent() async throws {
        let rig = Rig()
        try await rig.streaming()
        let outcomes = [
            rig.preview(.began, x: 0.10, y: 0.20),
            rig.preview(.began, slot: 1, x: 0.80, y: 0.20),
            rig.preview(.moved, x: 0.15, y: 0.25),
            rig.preview(.moved, slot: 1, x: 0.70, y: 0.30),
            rig.preview(.ended, slot: 1, x: 0.70, y: 0.30),
            rig.preview(.ended, x: 0.15, y: 0.25),
        ]
        XCTAssertEqual(outcomes, Array(repeating: .delivered, count: 6), "每一下都排进了回注队列")
        let source = rig.source
        try await waitUntil("六下都到了内容源") { source.touchTrace.count == 6 }
        XCTAssertEqual(
            source.touchTrace,
            [
                "began:0@0.10,0.20", "began:1@0.80,0.20", "moved:0@0.15,0.25", "moved:1@0.70,0.30",
                "ended:1@0.70,0.30", "ended:0@0.15,0.25",
            ], "先后、位置、手指编号都原样")
        await rig.end()
    }

    /// 上层一看到「出画面了」就可以送：编排器先让预览的触摸送得进来，再报那一声。
    func testThePreviewCanSendFromTheMomentStreamingIsReported() async throws {
        let rig = Rig(touchingAsStreamingIsReported: true)
        try await rig.streaming()
        XCTAssertEqual(rig.sentAsStreamingWasReported.list, [.delivered, .delivered])
        let source = rig.source
        try await waitUntil("那两下到了内容源") { source.touchPhases.count == 2 }
        XCTAssertEqual(source.touchPhases, ["began:0", "ended:0"])
        await rig.end()
    }

    func testWhileTheReceiverIsPressingThePreviewsWholeTouchIsVoid() async throws {
        let rig = Rig()
        try await rig.streaming()
        let (source, session) = (rig.source, rig.sink.sessions[0])
        session.touch(.began, slot: 0, x: 0.25, y: 0.50)
        try await waitUntil("车机的按下回注了") { source.heldSlots == [0] }

        XCTAssertEqual(rig.preview(.began, x: 0.60, y: 0.60), .receiverIsOperating, "车机那一头正按着")
        XCTAssertEqual(rig.preview(.moved, x: 0.61, y: 0.61), .ignored, "按下没送，后面的也不送")
        session.touch(.ended, slot: 0, x: 0.25, y: 0.50)
        try await waitUntil("车机的抬起回注了") { source.touchPhases.count == 2 }
        XCTAssertEqual(rig.preview(.moved, x: 0.62, y: 0.62), .ignored, "车机放手了，这一次触摸也接不上")
        XCTAssertEqual(rig.preview(.ended, x: 0.62, y: 0.62), .ignored)
        XCTAssertEqual(rig.preview(.began, x: 0.70, y: 0.70), .delivered, "抬起再按：这一次送得进去")
        XCTAssertEqual(rig.preview(.ended, x: 0.70, y: 0.70), .delivered)
        try await waitUntil("预览的那一次到了内容源") { source.touchTrace.count == 4 }
        XCTAssertEqual(
            source.touchTrace,
            ["began:0@0.25,0.50", "ended:0@0.25,0.50", "began:0@0.70,0.70", "ended:0@0.70,0.70"],
            "内容源看到的是两次完整的触摸，中间没有夹进被挡的那一次")
        await rig.end()
    }

    /// 车机放手之后，预览上一次被挡的手指还按着：这时预览新按下的也不算（整次作废，要全抬起再按）。答的是
    /// 「不算数」，不是「车机正在操作」——车机已经放手了，界面这时不该再说它在操作。
    func testAPressWhileAnEarlierVoidFingerIsStillDownIsVoidTooButNotBlamedOnTheReceiver() async throws {
        let rig = Rig()
        try await rig.streaming()
        let (source, session) = (rig.source, rig.sink.sessions[0])
        session.touch(.began, slot: 0, x: 0.50, y: 0.50)
        try await waitUntil("车机的按下回注了") { source.heldSlots == [0] }
        XCTAssertEqual(rig.preview(.began, slot: 0, x: 0.20, y: 0.20), .receiverIsOperating)
        session.touch(.ended, slot: 0, x: 0.50, y: 0.50)
        try await waitUntil("车机的抬起回注了") { source.touchTrace.count == 2 }

        XCTAssertEqual(
            rig.preview(.began, slot: 1, x: 0.80, y: 0.80), .ignored, "头一根被挡的还按着：第二根也不算，可车机没在操作")
        XCTAssertEqual(rig.preview(.moved, slot: 1, x: 0.70, y: 0.70), .ignored)
        XCTAssertEqual(rig.preview(.ended, slot: 1, x: 0.70, y: 0.70), .ignored)
        XCTAssertEqual(rig.preview(.ended, slot: 0, x: 0.20, y: 0.20), .ignored)
        XCTAssertEqual(rig.preview(.began, slot: 0, x: 0.30, y: 0.30), .delivered, "全抬起之后再按：送得进去")
        XCTAssertEqual(rig.preview(.ended, slot: 0, x: 0.30, y: 0.30), .delivered)
        try await waitUntil("预览的那一次到了内容源") { source.touchTrace.count == 4 }
        XCTAssertEqual(
            source.touchTrace,
            ["began:0@0.50,0.50", "ended:0@0.50,0.50", "began:0@0.30,0.30", "ended:0@0.30,0.30"],
            "被挡的那一次的两根手指，内容源一下都没收到")
        XCTAssertEqual(
            rig.touchNotes, ["blocked from=preview n=1", "blocked from=preview n=2", "preview state=first"],
            "没放行的两下按下各记一笔")
        await rig.end()
    }

    func testWhileThePreviewIsPressingTheReceiversTouchIsNotForwarded() async throws {
        let rig = Rig()
        try await rig.streaming()
        let (source, session) = (rig.source, rig.sink.sessions[0])
        XCTAssertEqual(rig.preview(.began, x: 0.10, y: 0.10), .delivered)
        session.touch(.began, slot: 0, x: 0.50, y: 0.50)
        session.touch(.moved, slot: 0, x: 0.55, y: 0.55)
        try await rig.receiverWasHeard(0)
        XCTAssertEqual(source.touchTrace, ["began:0@0.10,0.10"], "车机的按下、移动都没转；不是触摸的照转")

        XCTAssertEqual(rig.preview(.ended, x: 0.10, y: 0.10), .delivered)
        session.touch(.moved, slot: 0, x: 0.60, y: 0.60)
        session.touch(.ended, slot: 0, x: 0.60, y: 0.60)
        try await rig.receiverWasHeard(0)
        XCTAssertEqual(
            source.touchTrace, ["began:0@0.10,0.10", "ended:0@0.10,0.10"], "预览放手了，车机被挡的那一次也接不上")

        session.touch(.began, slot: 0, x: 0.30, y: 0.30)
        try await waitUntil("车机抬起再按的那一下回注了") { source.touchTrace.count == 3 }
        XCTAssertEqual(source.touchTrace.last, "began:0@0.30,0.30")
        await rig.end()
    }

    func testStoppingOperatingLetsGoOfTheFingersThePreviewStillHolds() async throws {
        let rig = Rig()
        try await rig.streaming()
        let (source, session) = (rig.source, rig.sink.sessions[0])
        rig.preview(.began, x: 0.10, y: 0.10)
        rig.preview(.began, slot: 1, x: 0.80, y: 0.80)
        rig.preview(.moved, x: 0.20, y: 0.30)
        rig.preview(.ended, slot: 1, x: 0.80, y: 0.80)
        rig.coordinator.previewStoppedOperating()
        try await waitUntil("补上取消") { source.touchTrace.count == 5 }
        XCTAssertEqual(source.touchTrace.last, "cancelled:0@0.20,0.30", "只放开还按着的那一根，位置是它最后所在的地方")
        XCTAssertEqual(source.heldSlots, [])

        XCTAssertEqual(rig.preview(.moved, x: 0.25, y: 0.35), .ignored, "放开之后迟到的移动不送")
        XCTAssertEqual(rig.preview(.ended, x: 0.25, y: 0.35), .ignored)
        rig.coordinator.previewStoppedOperating()
        // 操作权让出来了：车机现在按得进去。它排在上面那几下后面，它到了而没有多出别的，就是「只补一次」。
        session.touch(.began, slot: 0, x: 0.50, y: 0.50)
        try await waitUntil("车机的按下回注了") { source.touchTrace.count == 6 }
        XCTAssertEqual(source.touchTrace.last, "began:0@0.50,0.50")
        await rig.end()
    }

    func testStoppingOperatingLeavesTheReceiversFingersAlone() async throws {
        let rig = Rig()
        try await rig.streaming()
        let (source, session) = (rig.source, rig.sink.sessions[0])
        session.touch(.began, slot: 0, x: 0.50, y: 0.50)
        try await waitUntil("车机的按下回注了") { source.heldSlots == [0] }
        rig.coordinator.previewStoppedOperating()
        session.touch(.moved, slot: 0, x: 0.55, y: 0.55)
        session.touch(.ended, slot: 0, x: 0.55, y: 0.55)
        try await waitUntil("车机的移动、抬起回注了") { source.touchTrace.count >= 3 }
        XCTAssertEqual(
            source.touchTrace, ["began:0@0.50,0.50", "moved:0@0.55,0.55", "ended:0@0.55,0.55"],
            "预览没在操作：说「不操作了」什么都不变，车机这一次触摸照常走完")
        await rig.end()
    }

    /// 车机的触摸被预览挡着的时候会话断了：内容源没见过车机的按下，不替它补「取消」——补了会取消到预览
    /// 正按着的那一根上（两头的手指都从 0 编起）。
    func testASessionThatBreaksWhileItsTouchWasVoidDoesNotCancelThePreviewsFinger() async throws {
        let rig = Rig()
        try await rig.streaming()
        let (source, session) = (rig.source, rig.sink.sessions[0])
        XCTAssertEqual(rig.preview(.began, x: 0.10, y: 0.10), .delivered)
        session.touch(.began, slot: 0, x: 0.50, y: 0.50)
        try await rig.receiverWasHeard(0)
        try await rig.breakSession(0)
        try await rig.streaming(2)
        // 新会话建好之后编排器向内容源要一个关键帧，它排在上一条会话的收尾后面：它到了，收尾该补的都补完了。
        try await waitUntil("重连后要的那个关键帧到了内容源") { source.keyframeRequests >= 1 }
        XCTAssertEqual(source.touchTrace, ["began:0@0.10,0.10"], "预览的那根手指还按着，没人替它取消")

        XCTAssertEqual(rig.preview(.moved, x: 0.20, y: 0.20), .delivered, "预览这一次触摸接着走")
        XCTAssertEqual(rig.preview(.ended, x: 0.20, y: 0.20), .delivered)
        try await waitUntil("预览的移动、抬起到了内容源") { source.touchTrace.count == 3 }
        XCTAssertEqual(source.touchTrace, ["began:0@0.10,0.10", "moved:0@0.20,0.20", "ended:0@0.20,0.20"])
        await rig.end()
    }

    /// 接收端断了、正在重连的那一段，预览照样操作：回注队列是直接进内容源的，不经接收端。
    func testThePreviewKeepsOperatingWhileTheReceiverIsReconnecting() async throws {
        let rig = Rig()
        try await rig.streaming()
        let (source, sink) = (rig.source, rig.sink)
        sink.holdConnects()
        try await rig.breakSession(0)
        try await waitUntil("正在重连，停在连接那一步") { sink.connectsWaiting == 1 }
        XCTAssertEqual(rig.preview(.began, x: 0.40, y: 0.40), .delivered)
        try await waitUntil("重连当中的那一下按下到了内容源") { source.heldSlots == [0] }
        sink.releaseConnects()
        try await rig.streaming(2)
        XCTAssertEqual(rig.preview(.ended, x: 0.40, y: 0.40), .delivered, "连回来之后这一次触摸接着走")
        try await waitUntil("抬起到了内容源") { source.touchTrace.count == 2 }
        XCTAssertEqual(source.touchTrace, ["began:0@0.40,0.40", "ended:0@0.40,0.40"])
        await rig.end()
    }

    func testAPreviewTouchGoesNowhereBeforeTheCastHasStartedOrAfterItEnded() async throws {
        let idle = SessionCoordinator()
        let press = TouchEvent(phase: .began, point: NormalizedPoint(x: 0.5, y: 0.5), pointerID: 0)
        XCTAssertEqual(idle.previewTouch(press), .notCasting, "没在投")
        idle.previewStoppedOperating()

        let rig = Rig(holdingTheFirstConnect: true)
        let (source, sink, run) = (rig.source, rig.sink, rig.run)
        try await waitUntil("头一次连接停在半路") { sink.connectsWaiting == 1 }
        XCTAssertEqual(rig.preview(.began, x: 0.5, y: 0.5), .notCasting, "还没连上接收端，内容源还没起")
        sink.releaseConnects()
        try await rig.streaming()
        XCTAssertEqual(rig.preview(.moved, x: 0.6, y: 0.6), .ignored, "那一下按下没有留着等到现在才发")
        XCTAssertEqual(rig.preview(.ended, x: 0.6, y: 0.6), .ignored)

        run.cancel()
        await source.stop()
        try await waitUntil("编排器收尾") { run.isDone }
        XCTAssertEqual(rig.preview(.began, x: 0.5, y: 0.5), .notCasting, "这一次投屏收场了")
        rig.coordinator.previewStoppedOperating()
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(source.touchTrace, [], "从头到尾没有一下触摸到过内容源")
    }

    func testThePreviewsFingerIsLetGoWhenTheUserStops() async throws {
        let rig = Rig()
        try await rig.streaming()
        let (source, run) = (rig.source, rig.run)
        rig.preview(.began, slot: 1, x: 0.50, y: 0.50)
        try await waitUntil("按下回注了") { source.heldSlots == [1] }
        run.cancel()
        await source.stop()
        try await waitUntil("编排器收尾") { run.isDone }
        // 「取消」排在回注队列里、由回注任务送进源；编排器收尾不等它，所以这里等一下。
        try await waitUntil("补上取消") { source.touchTrace.count == 2 }
        XCTAssertEqual(source.touchTrace, ["began:1@0.50,0.50", "cancelled:1@0.50,0.50"])
    }

    func testThePreviewsFingerIsLetGoWhenTheSourceEnds() async throws {
        let rig = Rig()
        try await rig.streaming()
        let (source, run) = (rig.source, rig.run)
        rig.preview(.began, x: 0.50, y: 0.50)
        rig.preview(.moved, x: 0.60, y: 0.70)
        try await waitUntil("按下、移动回注了") { source.touchTrace.count == 2 }
        source.finishStream()
        try await waitUntil("编排器收尾") { run.isDone }
        XCTAssertNil(run.error)
        try await waitUntil("补上取消") { source.touchTrace.count == 3 }
        XCTAssertEqual(source.touchTrace.last, "cancelled:0@0.60,0.70")
        XCTAssertEqual(rig.preview(.ended, x: 0.60, y: 0.70), .notCasting)
    }

    // MARK: 记的那几笔

    /// 一头的按下被另一头挡了记一笔（第几回）；移动、抬起不算；预览的按下头一回送进去记一笔；收场记总数。
    func testABlockedPressIsNotedAndTheCastEndsWithTheTotals() async throws {
        let rig = Rig()
        try await rig.streaming()
        let (source, session, run) = (rig.source, rig.sink.sessions[0], rig.run)
        // 预览按着，车机点两次：两回被挡。
        XCTAssertEqual(rig.preview(.began, x: 0.1, y: 0.1), .delivered)
        for _ in 1...2 {
            session.touch(.began, slot: 0, x: 0.5, y: 0.5)
            session.touch(.moved, slot: 0, x: 0.6, y: 0.6)
            session.touch(.ended, slot: 0, x: 0.6, y: 0.6)
        }
        try await rig.receiverWasHeard(0)
        XCTAssertEqual(
            rig.touchNotes, ["preview state=first", "blocked from=receiver n=1", "blocked from=receiver n=2"])
        XCTAssertEqual(rig.preview(.ended, x: 0.1, y: 0.1), .delivered)

        // 车机按着，预览点一次：一回被挡。预览再按进去的那一下不再记「头一回」。
        // 等的是车机的这一下按下到了内容源——只看「有手指按着」不行，预览刚才那一下的抬起还在路上时也成立。
        session.touch(.began, slot: 0, x: 0.5, y: 0.5)
        try await waitUntil("车机的按下回注了") { source.touchTrace.last == "began:0@0.50,0.50" }
        XCTAssertEqual(rig.preview(.began, x: 0.2, y: 0.2), .receiverIsOperating)
        XCTAssertEqual(rig.preview(.moved, x: 0.3, y: 0.3), .ignored)
        XCTAssertEqual(rig.preview(.ended, x: 0.3, y: 0.3), .ignored)
        session.touch(.ended, slot: 0, x: 0.5, y: 0.5)
        try await waitUntil("车机的抬起回注了") { source.touchTrace.last == "ended:0@0.50,0.50" }
        XCTAssertEqual(rig.preview(.began, x: 0.2, y: 0.2), .delivered)
        XCTAssertEqual(rig.preview(.ended, x: 0.2, y: 0.2), .delivered)
        XCTAssertEqual(
            rig.touchNotes,
            [
                "preview state=first", "blocked from=receiver n=1", "blocked from=receiver n=2",
                "blocked from=preview n=1",
            ])

        run.cancel()
        await source.stop()
        try await waitUntil("编排器收尾") { run.isDone }
        XCTAssertEqual(
            rig.touchNotes.last, "summary previewPresses=2 previewBlocked=1 receiverBlocked=2",
            "收场记一笔总数：预览送进去两次按下，被挡一回；车机被挡两回")
        XCTAssertEqual(rig.touchNotes.count, 5)
    }

    /// 被挡得再多，逐条记的只有头几回；总数在收场那一笔里。
    func testOnlyTheFirstFewBlockedPressesAreNotedOneByOne() async throws {
        let rig = Rig()
        try await rig.streaming()
        let (source, session, run) = (rig.source, rig.sink.sessions[0], rig.run)
        let limit = 8
        XCTAssertEqual(rig.preview(.began, x: 0.1, y: 0.1), .delivered)
        for _ in 1...(limit + 5) {
            session.touch(.began, slot: 0, x: 0.5, y: 0.5)
            session.touch(.ended, slot: 0, x: 0.5, y: 0.5)
        }
        try await rig.receiverWasHeard(0)
        XCTAssertEqual(
            rig.touchNotes, ["preview state=first"] + (1...limit).map { "blocked from=receiver n=\($0)" })
        run.cancel()
        await source.stop()
        try await waitUntil("编排器收尾") { run.isDone }
        XCTAssertEqual(
            rig.touchNotes.last, "summary previewPresses=1 previewBlocked=0 receiverBlocked=\(limit + 5)")
    }

    /// 预览一下没按过、也没有谁被挡过的那一次投屏：这几笔一笔都不记（车机自己点屏幕是平常事）。
    func testACastWhereThePreviewNeverPressedLeavesNoneOfTheseNotes() async throws {
        let rig = Rig()
        try await rig.streaming()
        let (source, session, run) = (rig.source, rig.sink.sessions[0], rig.run)
        session.touch(.began, slot: 0, x: 0.5, y: 0.5)
        session.touch(.ended, slot: 0, x: 0.5, y: 0.5)
        try await waitUntil("车机的点按回注了") { source.touchTrace.count == 2 }
        XCTAssertEqual(rig.preview(.moved, x: 0.3, y: 0.3), .ignored, "没头的移动不算按下")
        rig.coordinator.previewStoppedOperating()
        run.cancel()
        await source.stop()
        try await waitUntil("编排器收尾") { run.isDone }
        XCTAssertEqual(rig.touchNotes, [])
    }

    /// 同一个编排器再投一次是新的一次：总数从头数，「头一回」也重新记。
    func testTheTotalsStartAfreshWhenTheSameCoordinatorCastsAgain() async throws {
        let (world, source, sink) = (FaultWorld(), ScriptedSource(), PuppetSink())
        let (coordinator, env, peer) = (SessionCoordinator(), world.env, sink.peer)
        let press = TouchEvent(phase: .began, point: NormalizedPoint(x: 0.5, y: 0.5), pointerID: 0)
        let lift = TouchEvent(phase: .ended, point: NormalizedPoint(x: 0.5, y: 0.5), pointerID: 0)
        for cast in 1...2 {
            let log = SessionLog()
            let run = Outcome {
                try await coordinator.run(
                    source: source, sink: sink, peer: peer, env: env, maxReconnects: 3,
                    backoff: .milliseconds(2), onEvent: { log.record($0) })
            }
            try await waitUntil("第 \(cast) 次：出画面了") { log.count("streaming") == 1 }
            XCTAssertEqual(coordinator.previewTouch(press), .delivered)
            XCTAssertEqual(coordinator.previewTouch(lift), .delivered)
            run.cancel()
            await source.stop()
            try await waitUntil("第 \(cast) 次：编排器收尾") { run.isDone }
            let notes = world.notes.notes.filter { $0.topic.hasPrefix("session.touch.") }
            XCTAssertEqual(notes.map(\.topic).filter { $0 == "session.touch.preview" }.count, cast)
            XCTAssertEqual(notes.filter { $0.topic == "session.touch.summary" }.count, cast)
            XCTAssertEqual(
                notes.last?.fields.map { "\($0.name)=\($0.value)" },
                ["previewPresses=1", "previewBlocked=0", "receiverBlocked=0"], "第 \(cast) 次只数它自己的")
        }
    }

    /// 两头抢着点同一个槽位：谁先按下谁操作。内容源看到的每一次触摸都是完整的一对——按下，接着是同一个位置
    /// 的抬起——中间不夹进另一头的。「问裁决」和「排进队列」不在同一把锁里的话，一头的抬起会排到另一头的
    /// 按下后面去（裁决那里它已经抬起了，队里它还按着）。
    ///
    /// 一轮一轮来：每一轮两头同时各点一下。每隔一阵等编排器把车机发的都看完——不然机器忙的时候看车机输入的
    /// 那个任务停在「按下看过了、抬起还没看」上，预览这一阵的点按全被挡，就验不到「抢」了（一口气各点四千下
    /// 的写法挤着跑 160 遍里碰到过 1 遍预览一下都没点进去）。
    func testBothSidesTappingTheSameFingerNeverInterleaveInTheQueue() async throws {
        let rig = Rig()
        try await rig.streaming()
        let (source, session, coordinator) = (rig.source, rig.sink.sessions[0], rig.coordinator)
        let here = NormalizedPoint(x: 0.25, y: 0.25)
        for round in 1...1500 {
            async let fromPreview: Void = {
                _ = coordinator.previewTouch(TouchEvent(phase: .began, point: here, pointerID: 0))
                _ = coordinator.previewTouch(TouchEvent(phase: .ended, point: here, pointerID: 0))
            }()
            async let fromReceiver: Void = {
                session.touch(.began, slot: 0, x: 0.75, y: 0.75)
                session.touch(.ended, slot: 0, x: 0.75, y: 0.75)
            }()
            _ = await (fromPreview, fromReceiver)
            if round % 50 == 0 { try await rig.receiverWasHeard(0) }
        }
        // 预览的每一下叫完就已经在队里；车机的要等编排器看过。最后这个记号排在两头所有的触摸后面。
        try await rig.receiverWasHeard(0)
        let trace = source.touchTrace
        var broken: [String] = []
        for index in stride(from: 0, to: trace.count - 1, by: 2) {
            let (down, up) = (trace[index], trace[index + 1])
            let lift = down.replacingOccurrences(of: "began", with: "ended")
            let whole = down.hasPrefix("began:0@") && up == lift
            if !whole, broken.count < 5 { broken.append("第 \(index) 条起：\(down)、\(up)") }
        }
        XCTAssertEqual(broken, [], "每一次触摸都是完整的一对")
        XCTAssertEqual(trace.count % 2, 0, "没有落单的")
        let fromPreview = trace.filter { $0 == "began:0@0.25,0.25" }.count
        let fromReceiver = trace.filter { $0 == "began:0@0.75,0.75" }.count
        XCTAssertEqual(fromPreview + fromReceiver, trace.count / 2)
        // 两头都点进去过才算验到了「抢」；只有一头进去的话这条用例什么都没验。
        XCTAssertGreaterThan(fromPreview, 0, "预览点进去过")
        XCTAssertGreaterThan(fromReceiver, 0, "车机点进去过")
        print("两头抢着点：预览点进去 \(fromPreview) 次，车机点进去 \(fromReceiver) 次")
        await rig.end()
    }

    /// 两头同时不停地送：预览按着一根手指拖，车机那边一边点（被挡着）、一边拧旋钮（不是触摸，照转）。
    /// 内容源看到的预览那一次触摸一下不少、先后不乱，车机的触摸一下没混进来，旋钮也照它拧的先后到。
    func testBothSidesSendingAtOnceKeepTheirOwnOrderAndDoNotMix() async throws {
        let rig = Rig()
        try await rig.streaming()
        let (source, session, coordinator) = (rig.source, rig.sink.sessions[0], rig.coordinator)
        let moves = 3000
        let turn: @Sendable (Int) -> RotaryEvent = { RotaryEvent($0 % 2 == 1 ? .stepCW : .stepCCW) }
        XCTAssertEqual(rig.preview(.began, x: 0, y: 0.5), .delivered)
        let refused = await withTaskGroup(of: Int.self) { group -> Int in
            group.addTask {
                var refused = 0
                for step in 1...moves {
                    let point = NormalizedPoint(x: Double(step) / Double(moves), y: 0.5)
                    let touch = TouchEvent(phase: .moved, point: point, pointerID: 0)
                    if coordinator.previewTouch(touch) != .delivered { refused += 1 }
                    if step % 64 == 0 { await Task.yield() }
                }
                return refused
            }
            group.addTask {
                for step in 1...moves {
                    session.touch(.began, slot: 0, x: 0.9, y: 0.9)
                    session.say(.rotary(turn(step)))
                    session.touch(.ended, slot: 0, x: 0.9, y: 0.9)
                    if step % 64 == 0 { await Task.yield() }
                }
                return 0
            }
            var total = 0
            for await count in group { total += count }
            return total
        }
        XCTAssertEqual(refused, 0, "预览握着操作权，它的每一下移动都送进去了")
        // 车机发的那些编排器都看过了，预览才抬起：抬早了，还排着没看的那几下点按就点得进去了。
        try await rig.receiverWasHeard(0)
        XCTAssertEqual(rig.preview(.ended, x: 1, y: 0.5), .delivered)
        try await waitUntil("预览的抬起到了内容源") { source.touchTrace.last?.hasPrefix("ended:0@") == true }

        var touches: [TouchEvent] = []
        var turns: [RotaryEvent] = []
        for event in source.inputs {
            switch event {
            case .touch(let touch): touches.append(touch)
            case .rotary(let turned): turns.append(turned)
            case .key: break
            default: XCTFail("内容源收到了没人发过的 \(event)")
            }
        }
        XCTAssertEqual(touches.count, moves + 2)
        XCTAssertEqual(touches.first?.phase, .began)
        XCTAssertEqual(touches.last?.phase, .ended)
        XCTAssertEqual(
            touches.dropFirst().dropLast().map(\.point.x), (1...moves).map { Double($0) / Double(moves) },
            "中间是预览的那三千下移动，照送的先后；车机在 (0.9, 0.9) 的点按一下没混进来")
        XCTAssertEqual(turns, (1...moves).map(turn), "车机的旋钮照转，先后也没乱")
        await rig.end()
    }
}
