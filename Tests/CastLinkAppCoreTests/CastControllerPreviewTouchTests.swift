import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CastLinkAppCore

/// 在手机的预览上直接操作，控制器这一层（`CastController.previewTouch(_:)` / `previewStoppedOperating()`）：
/// 界面送来的触摸到了正在投的那一次的内容源；预览收起、停止投屏时还按着的手指替它放开；没在投的时候不送。
/// 两头同时按怎么裁在编排器那一层验（`SessionPreviewTouchTests`）。
final class CastControllerPreviewTouchTests: XCTestCase {
    /// 回注给内容源的每一下触摸，写成 `1 began:0@0.10,0.20`：最前面是第几个内容源（每投一次新造一个）。
    private final class Journal: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        private var sources = 0

        var entries: [String] { lock.withLock { lines } }

        func nextSource() -> Int {
            lock.withLock {
                sources += 1
                return sources
            }
        }

        func record(_ touch: TouchEvent, source: Int) {
            let line = String(
                format: "%d %@:%d@%.2f,%.2f", source, "\(touch.phase)", touch.pointerID, touch.point.x,
                touch.point.y)
            lock.withLock { lines.append(line) }
        }
    }

    /// 内容源的 `stop()` 先停在这道门上，直到放行。不理会取消：`stop()` 是在已经取消的任务里叫的。
    private final class StopGate: @unchecked Sendable {
        private let opened = OneShotSignal()
        private let lock = NSLock()
        private var arrivals = 0

        /// 到过门口的有几个（门没开的话就是停在门上的）。
        var waiting: Int { lock.withLock { arrivals } }

        func release() { opened.fire() }

        func pass() async {
            lock.withLock { arrivals += 1 }
            let opened = self.opened
            await Task.detached { _ = await opened.wait() }.value
        }
    }

    /// 包着一个内容源：记下回注给它的每一下触摸；给了门的话 `stop()` 先停在门上。别的原样转。
    private final class TouchRecordingSource: ProjectionSource, @unchecked Sendable {
        private let inner: any ProjectionSource
        private let journal: Journal
        private let ordinal: Int
        private let stopGate: StopGate?

        init(inner: any ProjectionSource, journal: Journal, stopGate: StopGate?) {
            self.inner = inner
            self.journal = journal
            self.stopGate = stopGate
            ordinal = journal.nextSource()
        }

        var id: SourceID { inner.id }
        var capabilities: SourceCapabilities { inner.capabilities }

        func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
            try await inner.start(prefer: prefer, env: env)
        }

        func inject(_ event: InputEvent) async {
            if case .touch(let touch) = event { journal.record(touch, source: ordinal) }
            await inner.inject(event)
        }

        func reformat(to format: NegotiatedFormat) async -> Bool { await inner.reformat(to: format) }

        func stop() async {
            await stopGate?.pass()
            await inner.stop()
        }
    }

    private struct Rig: Sendable {
        let world = World()
        let sink = HeldSink()
        let journal = Journal()
        let controller: CastController

        init(stopsWaitAt stopGate: StopGate? = nil) {
            let (captures, journal) = (world.captures, self.journal)
            let sources = [
                SourceOption(id: TestScreenSource.sourceID) {
                    TouchRecordingSource(inner: captures.makeSource(), journal: journal, stopGate: stopGate)
                }
            ]
            controller = CastController(
                CastEnvironment(runtime: world.runtime, sinks: [sink], sources: sources, store: world.store))
        }

        /// 点了投屏（还不等它连上）。
        func cast() async throws {
            await controller.startDiscovery()
            let controller = self.controller
            try await waitUntil("接收端出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
            await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
        }

        /// 等内容源起来，出第一帧，等它到了接收端、控制器也说出着画面了。
        func picture() async throws {
            let (world, sink, controller) = (self.world, self.sink, self.controller)
            try await waitUntil("内容源起来了") { world.captures.latestSource?.isStarted == true }
            try await world.emitFrame(0)
            try await waitUntil("第一帧到了接收端，出着画面") {
                let streaming = isStreaming(await controller.snapshot)
                return streaming && !sink.videoFrames(inSession: sink.connects).isEmpty
            }
        }

        @discardableResult
        func preview(_ phase: TouchEvent.Phase, slot: Int = 0, x: Double, y: Double) -> PreviewTouchOutcome {
            controller.previewTouch(
                TouchEvent(phase: phase, point: NormalizedPoint(x: x, y: y), pointerID: slot))
        }

        func journalReaches(_ count: Int, _ what: String) async throws {
            let journal = self.journal
            try await waitUntil(what) { journal.entries.count == count }
        }
    }

    func testAPreviewTouchReachesTheSourceOfTheCastThatIsOn() async throws {
        let rig = Rig()
        try await rig.cast()
        try await rig.picture()
        let outcomes = [
            rig.preview(.began, x: 0.10, y: 0.20), rig.preview(.moved, x: 0.30, y: 0.40),
            rig.preview(.ended, x: 0.30, y: 0.40),
        ]
        XCTAssertEqual(outcomes, [.delivered, .delivered, .delivered])
        try await rig.journalReaches(3, "三下都到了内容源")
        XCTAssertEqual(
            rig.journal.entries, ["1 began:0@0.10,0.20", "1 moved:0@0.30,0.40", "1 ended:0@0.30,0.40"],
            "先后、位置原样")
        await rig.controller.stopCasting()
    }

    func testWhenNothingIsBeingCastAPreviewTouchGoesNowhere() async throws {
        let rig = Rig()
        XCTAssertEqual(rig.preview(.began, x: 0.5, y: 0.5), .notCasting, "没在投")
        rig.controller.previewStoppedOperating()
        rig.controller.previewWillHide(.offscreen)

        // 点了投屏、接收端还没连上：内容源还没起，同样不送，也不留着等出了画面再发。
        rig.sink.holdConnects()
        try await rig.cast()
        let sink = rig.sink
        try await waitUntil("停在连接那一步") { sink.connectsBegun == 1 }
        XCTAssertEqual(rig.preview(.began, x: 0.5, y: 0.5), .notCasting, "还没出画面")
        sink.releaseConnects()
        try await rig.picture()
        XCTAssertEqual(rig.preview(.moved, x: 0.6, y: 0.6), .ignored, "出画面之前的那一下按下没有留到现在")
        XCTAssertEqual(rig.preview(.ended, x: 0.6, y: 0.6), .ignored)

        await rig.controller.stopCasting()
        XCTAssertEqual(rig.preview(.began, x: 0.5, y: 0.5), .notCasting, "停了")
        _ = await rig.controller.snapshot
        XCTAssertEqual(rig.journal.entries, [], "从头到尾没有一下触摸到过内容源")
    }

    /// 预览收起来之后界面再也送不来「抬起」：收起的那一下（不管为什么收起）控制器替它放开。
    func testHidingThePreviewLetsGoOfTheFingerItHolds() async throws {
        let rig = Rig()
        try await rig.cast()
        try await rig.picture()
        var expected: [String] = []
        for (round, why) in PreviewHideReason.allCases.enumerated() {
            let x = 0.1 * Double(round + 1)
            XCTAssertEqual(rig.preview(.began, x: x, y: 0.5), .delivered, "\(why)")
            XCTAssertEqual(rig.preview(.moved, x: x, y: 0.6), .delivered, "\(why)")
            rig.controller.previewWillHide(why)
            expected += [
                String(format: "1 began:0@%.2f,0.50", x), String(format: "1 moved:0@%.2f,0.60", x),
                String(format: "1 cancelled:0@%.2f,0.60", x),
            ]
            try await rig.journalReaches(expected.count, "收起（\(why)）：补上取消")
            XCTAssertEqual(rig.journal.entries, expected, "\(why)")
            XCTAssertEqual(rig.preview(.ended, x: x, y: 0.6), .ignored, "放开之后迟到的抬起不送（\(why)）")
        }
        // 没有手指按着的时候收起：什么都不补。后面这一下按下排在它后面，它到了而没有多出别的。
        rig.controller.previewWillHide(.offscreen)
        XCTAssertEqual(rig.preview(.began, x: 0.9, y: 0.9), .delivered)
        try await rig.journalReaches(expected.count + 1, "再按的那一下到了内容源")
        XCTAssertEqual(rig.journal.entries.last, "1 began:0@0.90,0.90")
        await rig.controller.stopCasting()
    }

    func testSayingThePreviewStoppedOperatingLetsGoOfTheFingerItHolds() async throws {
        let rig = Rig()
        try await rig.cast()
        try await rig.picture()
        rig.preview(.began, x: 0.20, y: 0.20)
        rig.preview(.began, slot: 1, x: 0.70, y: 0.70)
        rig.controller.previewStoppedOperating()
        try await rig.journalReaches(4, "两根手指都补上取消")
        XCTAssertEqual(
            rig.journal.entries,
            [
                "1 began:0@0.20,0.20", "1 began:1@0.70,0.70", "1 cancelled:0@0.20,0.20",
                "1 cancelled:1@0.70,0.70",
            ])
        await rig.controller.stopCasting()
    }

    /// 点了停止：预览还按着的手指当场放开、之后送来的不再送——内容源收尾拖着的时候也是，不等它停完。
    func testStoppingTheCastLetsGoAtOnceEvenWhileTheSourceIsSlowToStop() async throws {
        let gate = StopGate()
        let rig = Rig(stopsWaitAt: gate)
        try await rig.cast()
        try await rig.picture()
        XCTAssertEqual(rig.preview(.began, x: 0.30, y: 0.40), .delivered)
        try await rig.journalReaches(1, "按下到了内容源")

        let controller = rig.controller
        let stopping = Task { await controller.stopCasting() }
        // 停内容源的不止一处（收尾的那个任务、被取消的编排器）：有一个到了门口就行。
        try await waitUntil("内容源正在停，停在门上") { gate.waiting >= 1 }
        try await rig.journalReaches(2, "内容源还没停完，取消已经补上了")
        XCTAssertEqual(rig.journal.entries.last, "1 cancelled:0@0.30,0.40")
        XCTAssertEqual(rig.preview(.began, x: 0.50, y: 0.50), .notCasting, "已经点了停止：内容源还没停完也不再送")
        gate.release()
        await stopping.value
        XCTAssertEqual(rig.journal.entries.count, 2, "收尾时不再补第二次")
    }

    /// 上一次投屏里按着的手指不带到下一次：新的一次要重新按下，送到的是新的那个内容源。
    func testTheNextCastStartsWithNoFingerDown() async throws {
        let rig = Rig()
        try await rig.cast()
        try await rig.picture()
        XCTAssertEqual(rig.preview(.began, x: 0.10, y: 0.10), .delivered)
        await rig.controller.stopCasting()
        try await rig.journalReaches(2, "上一次的那根手指放开了")

        try await rig.cast()
        let world = rig.world
        try await waitUntil("第二个内容源造出来了") { world.captures.count == 2 }
        try await rig.picture()
        XCTAssertEqual(rig.preview(.moved, x: 0.20, y: 0.20), .ignored, "上一次按下的不算数")
        XCTAssertEqual(rig.preview(.began, x: 0.30, y: 0.30), .delivered)
        XCTAssertEqual(rig.preview(.ended, x: 0.30, y: 0.30), .delivered)
        try await rig.journalReaches(4, "新的一次的两下到了内容源")
        XCTAssertEqual(
            rig.journal.entries,
            ["1 began:0@0.10,0.10", "1 cancelled:0@0.10,0.10", "2 began:0@0.30,0.30", "2 ended:0@0.30,0.30"])
        await rig.controller.stopCasting()
    }
}
