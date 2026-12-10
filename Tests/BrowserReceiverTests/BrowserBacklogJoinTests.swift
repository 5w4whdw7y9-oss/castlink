import CastLinkCore
import Foundation
import XCTest

@testable import BrowserReceiver

/// 新连上的观众从「留着的那一段画面」接上（最近一个关键帧和它之后的每一帧，`BrowserJoinBacklog`），不向内容源
/// 要关键帧：内容源是车载界面时每要一次手机就把编码器拆了重建，所有观众的画面都跟着糊一下。
///
/// 这里摆的是单个观众会话这一层——给不给得出那一段、给的是什么，由用例定。那一段怎么留见
/// `BrowserJoinBacklogTests`；多观众会话里两头接起来见 `BrowserMultiViewerBacklogTests`。
final class BrowserBacklogJoinTests: XCTestCase {
    /// 用例放进去的「留着的那一段」，和会话回调来的两样：为什么要了关键帧、从哪一段接上的。
    private final class Hooks: @unchecked Sendable {
        private let lock = NSLock()
        private var kept: BrowserJoinBacklog.Segment?
        private var joined: [BrowserJoinBacklog.Segment] = []
        private var asked: [String] = []
        private var readies = 0

        func noteArrival() { lock.withLock { readies += 1 } }
        /// 会话开始处理「准备好了」的次数。
        var arrivals: Int { lock.withLock { readies } }
        func keep(_ segment: BrowserJoinBacklog.Segment?) { lock.withLock { kept = segment } }
        var segment: BrowserJoinBacklog.Segment? { lock.withLock { kept } }
        func noteJoin(_ segment: BrowserJoinBacklog.Segment) { lock.withLock { joined.append(segment) } }
        func noteAsk(_ why: String) { lock.withLock { asked.append(why) } }
        var joins: [BrowserJoinBacklog.Segment] { lock.withLock { joined } }
        var asks: [String] { lock.withLock { asked } }
    }

    private struct Viewer {
        let channel = GatedBrowserChannel()
        let clock = ManualMicroClock()
        let inputs = RecordedInputs()
        let hooks = Hooks()
        let session: BrowserReceiverSession

        init() {
            let (clock, hooks, inputs) = (clock, hooks, inputs)
            let session = BrowserReceiverSession(
                channel: channel,
                format: BrowserReceiverSession.VideoFormat(
                    codec: "h264", descriptionBase64: "", width: 1280, height: 720, fps: 30, name: "t"),
                videoBytes: .annexB, nowMicros: { clock.now },
                onArrival: { _, _ in hooks.noteArrival() },
                onKeyframeAsk: { hooks.noteAsk($0) },
                joinBacklog: { hooks.segment },
                onBacklogJoin: { hooks.noteJoin($0) })
            self.session = session
            Task { await session.run() }
            Task {
                for await event in session.inputEvents { inputs.record(event) }
                inputs.markFinished()
            }
        }

        /// 浏览器说「准备好了」，等会话处理完（第 `time` 次）、要发的都发了。
        func ready(
            decoder: String = "webcodecs", h265: Bool = true, time: Int = 1, file: StaticString = #filePath,
            line: UInt = #line
        ) async throws {
            let hooks = hooks
            XCTAssertEqual(hooks.arrivals, time - 1, file: file, line: line)
            channel.push(#"{"type":"ready","decoder":"\#(decoder)","viewer":"v","h265":\#(h265)}"#)
            try await eventually("会话开始处理第 \(time) 次 ready", file: file, line: line) {
                hooks.arrivals == time
            }
            // 处理「准备好了」中间不让出：再进一次这个会话，回来时它已经处理完。
            _ = await session.backlogJoins
            try await settle(file: file, line: line)
        }

        func settle(file: StaticString = #filePath, line: UInt = #line) async throws {
            let session = session
            try await eventually("发送队列发空", file: file, line: line) { session.pendingOutboundBytes == 0 }
        }

        /// 浏览器那头断开，等回注内容源的输入流收尾：之后 `inputs` 里的就是全部。
        func hangUp(file: StaticString = #filePath, line: UInt = #line) async throws {
            channel.hangUp()
            let inputs = inputs
            try await eventually("输入流收尾", file: file, line: line) { inputs.finished }
        }
    }

    private static func video(_ frame: MediaFrame) -> VideoFrame {
        guard case .video(let video) = frame else { fatalError("要的是画面") }
        return video
    }

    /// 一段留着的画面：关键帧打头，后面 `deltas` 帧增量帧；最后一帧的序号是 `through`。
    private static func segment(deltas: Int = 2, through: Int, ageMicros: Double = 300_000)
        -> BrowserJoinBacklog.Segment
    {
        let frames = [video(ReviewFrames.key())] + (0..<deltas).map { video(ReviewFrames.delta(10 + $0)) }
        return BrowserJoinBacklog.Segment(
            frames: frames, through: through, bytes: frames.reduce(0) { $0 + $1.annexB.count },
            ageMicros: ageMicros)
    }

    /// 手里留着一段的时候连上的观众：这一段原样给它（关键帧打头、次序不变），它当场就能起解；不向内容源要。
    func testAViewerJoiningWhileASegmentIsKeptStartsFromItAndAsksForNothing() async throws {
        let viewer = Viewer()
        try await eventually("问候到了") { viewer.channel.deliveredCount == 1 }
        viewer.hooks.keep(Self.segment(through: 7))
        try await viewer.ready()

        XCTAssertEqual(viewer.channel.deliveredKinds, ["text:hello", "text:format", "key", "delta", "delta"])
        XCTAssertEqual(viewer.hooks.asks, [], "没向内容源要")
        XCTAssertEqual(viewer.hooks.joins.map(\.through), [7])
        XCTAssertEqual(viewer.hooks.joins.map(\.frames.count), [3])
        let joins = await viewer.session.backlogJoins
        XCTAssertEqual(joins, 1)
        try await viewer.hangUp()
        XCTAssertEqual(viewer.inputs.keyframeRequests, 0, "回注内容源的输入里没有关键帧请求")
    }

    /// 取那一段和「轮到它收现场的帧」之间没有先后保证：那一段里有的帧，现场可能还会再轮到它一次。序号不大于
    /// 那一段最后一帧的不再给；之后的照常给，次序不变。没有序号的（单独用这个会话的）不受影响。
    func testFramesAlreadyGivenWithTheSegmentAreNotGivenAgain() async throws {
        let viewer = Viewer()
        try await eventually("问候到了") { viewer.channel.deliveredCount == 1 }
        viewer.hooks.keep(Self.segment(through: 7))
        try await viewer.ready()

        await viewer.session.send(ReviewFrames.delta(), sequence: 6)
        await viewer.session.send(ReviewFrames.delta(), sequence: 7)
        try await viewer.settle()
        XCTAssertEqual(viewer.channel.deliveredVideoKinds, ["key", "delta", "delta"], "那一段里给过的不再给")

        await viewer.session.send(ReviewFrames.delta(), sequence: 8)
        await viewer.session.send(ReviewFrames.key(), sequence: 9)
        await viewer.session.send(ReviewFrames.delta())
        try await viewer.settle()
        XCTAssertEqual(
            viewer.channel.deliveredVideoKinds, ["key", "delta", "delta", "delta", "key", "delta"],
            "之后的照常给")
        try await viewer.hangUp()
    }

    /// 手里没有留着的（还没来过关键帧、过了时限、超了量）：和原来一样，向内容源要一个。
    func testWithNothingKeptTheViewerAsksAsBefore() async throws {
        let viewer = Viewer()
        try await eventually("问候到了") { viewer.channel.deliveredCount == 1 }
        try await viewer.ready()

        XCTAssertEqual(viewer.hooks.asks, ["join"])
        XCTAssertEqual(viewer.hooks.joins.count, 0)
        XCTAssertEqual(viewer.channel.deliveredKinds, ["text:hello", "text:format"])
        let joins = await viewer.session.backlogJoins
        XCTAssertEqual(joins, 0)
        // 之后来的帧不管带什么序号都照常：从第一个关键帧起。
        await viewer.session.send(ReviewFrames.delta(), sequence: 3)
        await viewer.session.send(ReviewFrames.key(), sequence: 4)
        await viewer.session.send(ReviewFrames.delta(), sequence: 5)
        try await viewer.settle()
        XCTAssertEqual(viewer.channel.deliveredVideoKinds, ["key", "delta"])
        try await viewer.hangUp()
        XCTAssertEqual(viewer.inputs.keyframeRequests, 1)
    }

    /// 页面换了解码器、重新说「准备好了」：对面是个全新的解码器，再从留着的那一段接一遍（那时留着的是哪一段
    /// 就是哪一段），照样不要。
    func testAViewerThatSaysReadyAgainStartsFromTheKeptSegmentAgain() async throws {
        let viewer = Viewer()
        try await eventually("问候到了") { viewer.channel.deliveredCount == 1 }
        viewer.hooks.keep(Self.segment(through: 7))
        try await viewer.ready()
        await viewer.session.send(ReviewFrames.delta(), sequence: 8)
        try await viewer.settle()
        XCTAssertEqual(viewer.channel.deliveredVideoKinds, ["key", "delta", "delta", "delta"])

        // 这时留着的那一段多了第 8 帧。
        viewer.hooks.keep(Self.segment(deltas: 3, through: 8))
        try await viewer.ready(time: 2)
        XCTAssertEqual(
            viewer.channel.deliveredKinds,
            [
                "text:hello", "text:format", "key", "delta", "delta", "delta",
                "text:format", "key", "delta", "delta", "delta",
            ])
        await viewer.session.send(ReviewFrames.delta(), sequence: 8)
        await viewer.session.send(ReviewFrames.delta(), sequence: 9)
        try await viewer.settle()
        XCTAssertEqual(viewer.channel.deliveredVideoKinds.count, 9, "第 8 帧随第二段给过了，只多第 9 帧")
        XCTAssertEqual(viewer.hooks.asks, [])
        XCTAssertEqual(viewer.hooks.joins.map(\.through), [7, 8])
        try await viewer.hangUp()
    }

    /// 走 MSE 的观众一样从那一段接上：先是格式和初始化段，然后关键片段、增量片段。
    func testAnMSEViewerStartsFromTheKeptSegmentToo() async throws {
        let viewer = Viewer()
        try await eventually("问候到了") { viewer.channel.deliveredCount == 1 }
        let deltas = [H264Fixtures.delta, H264Fixtures.delta2].map { H264Fixtures.annexB([$0]) }
        let frames = [
            VideoFrame(codec: .h264, annexB: H264Fixtures.keyframe64x48, ptsNanos: 0, keyframe: true),
            VideoFrame(codec: .h264, annexB: deltas[0], ptsNanos: 1, keyframe: false),
            VideoFrame(codec: .h264, annexB: deltas[1], ptsNanos: 2, keyframe: false),
        ]
        viewer.hooks.keep(
            BrowserJoinBacklog.Segment(
                frames: frames, through: 3, bytes: frames.reduce(0) { $0 + $1.annexB.count }, ageMicros: 0))
        try await viewer.ready(decoder: "mse")

        XCTAssertEqual(
            viewer.channel.deliveredKinds, ["text:hello", "text:format", "init", "fkey", "fdelta", "fdelta"])
        XCTAssertEqual(viewer.hooks.asks, [])
        try await viewer.hangUp()
    }

    /// 这个观众播不了留着的那一段的编码（H.265，它说了解不了）：照旧只提示一次、不给画面——也不去要关键帧，
    /// 要来的还是它播不了的。
    func testAViewerThatCannotPlayTheKeptSegmentGetsTheNoticeAndAsksForNothing() async throws {
        let viewer = Viewer()
        try await eventually("问候到了") { viewer.channel.deliveredCount == 1 }
        let frames = [Self.video(ReviewFrames.h265(key: true)), Self.video(ReviewFrames.h265(key: false))]
        viewer.hooks.keep(
            BrowserJoinBacklog.Segment(
                frames: frames, through: 2, bytes: frames.reduce(0) { $0 + $1.annexB.count }, ageMicros: 0))
        try await viewer.ready(h265: false)

        XCTAssertEqual(viewer.channel.deliveredKinds, ["text:hello", "text:format", "text:notice"])
        XCTAssertEqual(viewer.hooks.asks, [])
        XCTAssertEqual(viewer.hooks.joins.count, 0, "没起得来，不算从这一段接上了")
        let joins = await viewer.session.backlogJoins
        XCTAssertEqual(joins, 0)
        try await viewer.hangUp()
        XCTAssertEqual(viewer.inputs.keyframeRequests, 0)
    }
}
