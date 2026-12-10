import CastLinkCore
import CastLinkPorts
import Foundation
import XCTest

@testable import BrowserReceiver

private final class ManualViewerListener: BrowserChannelListener, @unchecked Sendable {
    let viewers: AsyncStream<any BrowserChannel>
    private let continuation: AsyncStream<any BrowserChannel>.Continuation

    init() {
        var continuation: AsyncStream<any BrowserChannel>.Continuation!
        self.viewers = AsyncStream { continuation = $0 }
        self.continuation = continuation
    }

    func connect(_ channel: any BrowserChannel) { continuation.yield(channel) }
    func close() async { continuation.finish() }
}

/// 记到某个主题的那一笔时停在那里，直到 `release()`：把「记这一笔」前后的那一小段撑大。别的主题不管。
/// 最多按 10 秒（按着的是调用方的线程；没人来放也不至于把整包卡死，`gaveUp` 说得出是等不及自己走的）。
private final class HoldingNotes: DiagnosticNotes, @unchecked Sendable {
    private let topic: String
    private let condition = NSCondition()
    private var holding = false
    private var released = false
    private var timedOut = false

    init(topic: String) { self.topic = topic }

    var isHolding: Bool { condition.withLock { holding } }
    var gaveUp: Bool { condition.withLock { timedOut } }

    func record(_ note: DiagnosticNote) {
        guard note.topic == topic else { return }
        condition.withLock {
            holding = true
            let limit = Date().addingTimeInterval(10)
            while !released {
                if !condition.wait(until: limit) {
                    timedOut = true
                    break
                }
            }
        }
    }

    func release() {
        condition.withLock {
            released = true
            condition.broadcast()
        }
    }
}

/// 多观众会话上的互不拖累、一次只一位操作、任务句柄不累积。
final class BrowserMultiViewerRegressionTests: XCTestCase {
    private struct Rig: Sendable {
        let listener: ManualViewerListener
        let clock: ManualMicroClock
        let sink: BrowserMultiViewerSession
        let inputs: RecordedInputs
    }

    private func makeRig() -> Rig {
        let listener = ManualViewerListener()
        let clock = ManualMicroClock()
        let sink = BrowserMultiViewerSession(listener: listener, format: .hd1080p30, nowMicros: { clock.now })
        sink.start()
        let inputs = RecordedInputs()
        Task {
            for await event in sink.inputEvents { inputs.record(event) }
            inputs.markFinished()
        }
        return Rig(listener: listener, clock: clock, sink: sink, inputs: inputs)
    }

    /// 接入一个观众并完成 ready。
    private func join(
        _ rig: Rig, file: StaticString = #filePath, line: UInt = #line
    ) async throws -> GatedBrowserChannel {
        let channel = GatedBrowserChannel()
        let viewersBefore = rig.sink.viewerCount
        let requestsBefore = rig.inputs.keyframeRequests
        rig.listener.connect(channel)
        try await eventually("观众接入", file: file, line: line) { rig.sink.viewerCount == viewersBefore + 1 }
        // 各用各的页面编号：同一个编号五秒之内只为「刚连上」要一次关键帧（`BrowserJoinAskSpacing`）。
        let page = TestPageNumbers.shared.next()
        channel.push(#"{"type":"ready","decoder":"webcodecs","viewer":"\#(page)","h265":true}"#)
        try await eventually("观众就绪", file: file, line: line) {
            rig.inputs.keyframeRequests == requestsBefore + 1
        }
        try await eventually("hello 与 format 已送达", file: file, line: line) {
            channel.deliveredKinds == ["text:hello", "text:format"]
        }
        return channel
    }

    // MARK: - 互不拖累与任务句柄不累积

    func testViewerThatStoppedReadingDoesNotHoldUpTheOthers() async throws {
        let rig = makeRig()
        let healthy = try await join(rig)
        let stuck = try await join(rig)
        stuck.block()

        // 4 MiB 画面广播给两位观众，其中一位一个字节都不收。
        let frames = 200
        let done = CompletionFlag()
        let sending = Task {
            for index in 0..<frames {
                try? await rig.sink.send(index == 0 ? ReviewFrames.key(20_000) : ReviewFrames.delta(20_000))
                // 卡住的那位：等它的首帧确实交给了网络再灌其余的，之后的断言才不取决于调度。
                while index == 0, stuck.parkedSends == 0, !Task.isCancelled { await Task.yield() }
                // 别让正常观众自己攒出拥塞（它的发送任务若一时没轮到）：落后超过 30 帧就等它一下。
                while healthy.deliveredCount < 2 + index - 30, !Task.isCancelled { await Task.yield() }
            }
            done.set()
        }
        do {
            try await eventually("一位观众不收数据，广播也要照常进行", seconds: 10) { done.isSet }
        } catch {
            sending.cancel()
            stuck.unblock()
            await sending.value
            throw error
        }

        try await eventually("正常观众收齐全部画面") { healthy.deliveredVideoKinds.count == frames }
        XCTAssertEqual(healthy.deliveredVideoKinds, ["key"] + Array(repeating: "delta", count: frames - 1))
        XCTAssertEqual(stuck.deliveredVideoKinds, [])
        XCTAssertEqual(stuck.closeCount, 0, "还没卡够 10 秒，不该被踢")
        XCTAssertEqual(rig.sink.viewerCount, 2)

        // 卡够了：被断开、移出，登记的任务句柄一并移除。
        rig.clock.advance(seconds: 11)
        try await rig.sink.send(ReviewFrames.delta(100))
        try await eventually("卡住的观众被断开") { stuck.closeCount >= 1 }
        try await eventually("并移出观众名单") { rig.sink.viewerCount == 1 }
        try await eventually("它的任务句柄也移除了") { rig.sink.trackedViewerTaskCount == 1 }
        await rig.sink.teardown()
    }

    func testTaskHandlesDoNotAccumulateAsViewersComeAndGo() async throws {
        let rig = makeRig()
        for round in 0..<40 {
            let channel = GatedBrowserChannel()
            rig.listener.connect(channel)
            try await eventually("第 \(round) 位观众接入并登记") {
                rig.sink.viewerCount == 1 && rig.sink.trackedViewerTaskCount == 1
            }
            channel.hangUp()
            try await eventually("第 \(round) 位观众离开") { rig.sink.viewerCount == 0 }
        }
        try await eventually("没有残留的任务句柄") { rig.sink.trackedViewerTaskCount == 0 }
        await rig.sink.teardown()
    }

    /// 收场和「新观众正在登记」撞在一起：观众已经上了名单、它的任务还没登记上，收场这时把登记着的任务都取消
    /// 了——晚登记的这一位没人再来取消。监听口关的时候会不会把已经接进来的连接关掉是它的事（真的那个和仿真里
    /// 那个会，这里用的这个不会）；会话自己得把它放走，不能靠别人兜着。
    ///
    /// 撞到过（整包八路挤三核）：`BrowserWindowFollowingTests` 收场之后等「观众都走了」等满 30 秒。
    /// 这里把那一小段撑大：记「来了」那一笔的时候按住（那一笔记在上名单之后、起任务之前），收场走完再放。
    func testAViewerWhoseTasksStartAfterTheSessionEndedIsLetGoToo() async throws {
        let listener = ManualViewerListener()
        let notes = HoldingNotes(topic: "browser.viewer.connected")
        let sink = BrowserMultiViewerSession(
            listener: listener, format: .hd1080p30, nowMicros: { 0 }, notes: notes)
        sink.start()
        let channel = GatedBrowserChannel()
        listener.connect(channel)
        try await eventually("观众上了名单，登记走到一半") { notes.isHolding }
        XCTAssertEqual(sink.viewerCount, 1)
        XCTAssertEqual(sink.trackedViewerTaskCount, 0, "它的任务还没起")

        await sink.teardown()
        XCTAssertEqual(sink.viewerCount, 1, "收场走完了，这一位还在名单上：它的任务还没起，没有人能摘它")

        notes.release()
        try await eventually("晚登记的这一位也走了") { sink.viewerCount == 0 }
        XCTAssertEqual(sink.trackedViewerTaskCount, 0, "没有留下没人管的任务")
        XCTAssertFalse(notes.gaveUp, "按住的那一笔是放开的，不是等不及自己走的")
    }

    // MARK: - 一次只允许一位观众操作

    func testOnlyOneViewerOperatesAtATime() async throws {
        let rig = makeRig()
        let first = try await join(rig)
        let second = try await join(rig)

        first.push(#"{"type":"touches","points":[{"id":1,"x":0.125,"y":0.5}]}"#)
        try await eventually("第一位按下") { rig.inputs.touches == ["began:0@0.125"] }

        // 第二位在此期间按下、移动、抬起：全部不转发。
        second.push(#"{"type":"touches","points":[{"id":1,"x":0.875,"y":0.5}]}"#)
        second.push(#"{"type":"touches","points":[{"id":1,"x":0.75,"y":0.5}]}"#)
        second.push(#"{"type":"touches","points":[]}"#)
        // 同一位观众的事件按序转发：等它随后的这个关键帧请求出现，就说明上面三条触摸都已经过了仲裁。
        // （页面自己开口要的那一种：它刚连上要过一次，再说一遍「准备好了」五秒之内不会再要。）
        let requestsBefore = rig.inputs.keyframeRequests
        second.push(#"{"type":"keyframe"}"#)
        try await eventually("第二位的事件都已过仲裁") { rig.inputs.keyframeRequests == requestsBefore + 1 }
        XCTAssertEqual(rig.inputs.touches, ["began:0@0.125"], "别人正在操作：第二位的触摸不转发")

        first.push(#"{"type":"touches","points":[{"id":1,"x":0.25,"y":0.5}]}"#)
        first.push(#"{"type":"touches","points":[]}"#)
        try await eventually("第一位的手势完整送达") {
            rig.inputs.touches == ["began:0@0.125", "moved:0@0.25", "ended:0@0.25"]
        }

        // 第一位全部抬起后，第二位可以操作了。
        second.push(#"{"type":"touches","points":[{"id":2,"x":0.875,"y":0.5}]}"#)
        try await eventually("轮到第二位") { rig.inputs.touches.last == "began:0@0.875" }
        await rig.sink.teardown()
    }

    func testOperatorDisconnectingReleasesControl() async throws {
        let rig = makeRig()
        let first = try await join(rig)
        let second = try await join(rig)

        first.push(#"{"type":"touches","points":[{"id":1,"x":0.125,"y":0.5}]}"#)
        try await eventually("第一位按下") { rig.inputs.touches == ["began:0@0.125"] }
        first.hangUp()  // 按着的时候断线
        try await eventually("替它抬起") { rig.inputs.touches == ["began:0@0.125", "ended:0@0.125"] }

        second.push(#"{"type":"touches","points":[{"id":5,"x":0.875,"y":0.5}]}"#)
        try await eventually("操作权已释放，第二位可以操作") { rig.inputs.touches.last == "began:0@0.875" }
        await rig.sink.teardown()
    }

    /// 被挡着的那位观众没抬手指就断了线：它的会话收尾替它抬起的那一下照样过裁决，它在裁决里「被挡着还没抬起」的
    /// 账跟着销掉，握着操作权的那一位不受影响。账留着的话，裁决里一直挂着一位已经不在的观众。
    func testABlockedViewerDisconnectingWithItsFingerStillDownLeavesNothingBehind() async throws {
        let rig = makeRig()
        let first = try await join(rig)
        let second = try await join(rig)
        XCTAssertTrue(rig.sink.touchArbiterIsIdle)

        first.push(#"{"type":"touches","points":[{"id":1,"x":0.125,"y":0.5}]}"#)
        try await eventually("第一位按下") { rig.inputs.touches == ["began:0@0.125"] }
        second.push(#"{"type":"touches","points":[{"id":1,"x":0.875,"y":0.5}]}"#)
        // 同一位观众的事件按序转发：它随后的这个关键帧请求出现，就说明那一下按下已经过了裁决（被挡了）。
        let requestsBefore = rig.inputs.keyframeRequests
        second.push(#"{"type":"keyframe"}"#)
        try await eventually("第二位的按下已过裁决") { rig.inputs.keyframeRequests == requestsBefore + 1 }

        second.hangUp()  // 被挡着、手指没抬就断线
        try await eventually("第二位走了") { rig.sink.viewerCount == 1 }
        first.push(#"{"type":"touches","points":[{"id":1,"x":0.25,"y":0.5}]}"#)
        first.push(#"{"type":"touches","points":[]}"#)
        try await eventually("第一位的手势完整送达，第二位的一下都没混进来") {
            rig.inputs.touches == ["began:0@0.125", "moved:0@0.25", "ended:0@0.25"]
        }
        try await eventually("裁决里谁的账都不剩") { rig.sink.touchArbiterIsIdle }
        await rig.sink.teardown()
    }
}
