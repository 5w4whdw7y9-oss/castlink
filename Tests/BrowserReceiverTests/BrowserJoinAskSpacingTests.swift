import CastLinkCore
import Foundation
import XCTest

@testable import BrowserReceiver

/// 同一个页面编号五秒之内只为「刚连上」向内容源要一次关键帧（`BrowserJoinAskSpacing`）。
///
/// 内容源是车载界面时每要一次手机就把编码器拆了重建，所有观众的画面都跟着糊一下；一个不停掉线重连的页面
/// 每连一回都是一位新观众、每回都要一次。页面自己会退避，但它是对端，这头不能指望它。
///
/// 三层：那张表本身；单个观众会话拿到「现在不能要」之后怎么欠着、什么时候补上；多观众会话里同一个页面
/// 前后连两回（那一层的两条在 `BrowserViewerDiagnosticsTests`，和别的记录摆在一起）。
final class BrowserJoinAskSpacingTests: XCTestCase {
    // MARK: 那张表

    func testTheSamePageMayAskOnceInFiveSeconds() {
        var spacing = BrowserJoinAskSpacing()
        XCTAssertTrue(spacing.take(viewer: "p", nowMicros: 1_000_000))
        XCTAssertFalse(spacing.take(viewer: "p", nowMicros: 1_000_001))
        XCTAssertFalse(spacing.take(viewer: "p", nowMicros: 5_999_999), "差一微秒满五秒")
        XCTAssertTrue(spacing.take(viewer: "p", nowMicros: 6_000_000), "满五秒")
        XCTAssertFalse(spacing.take(viewer: "p", nowMicros: 10_999_999), "从上一次要成的那一下重新算")
        XCTAssertTrue(spacing.take(viewer: "p", nowMicros: 11_000_000))
    }

    /// 没要成的那几下不把下一次往后推：五秒是从上一次**要成**算的，一个一秒连一回的页面第五秒照样要得到。
    func testBeingTurnedDownDoesNotPushTheNextTurnBack() {
        var spacing = BrowserJoinAskSpacing()
        XCTAssertTrue(spacing.take(viewer: "p", nowMicros: 0))
        for second in 1...4 {
            XCTAssertFalse(spacing.take(viewer: "p", nowMicros: Double(second) * 1_000_000))
        }
        XCTAssertTrue(spacing.take(viewer: "p", nowMicros: 5_000_000))
    }

    func testPagesAreCountedSeparately() {
        var spacing = BrowserJoinAskSpacing()
        XCTAssertTrue(spacing.take(viewer: "a", nowMicros: 0))
        XCTAssertTrue(spacing.take(viewer: "b", nowMicros: 1), "另一个页面不受它影响")
        XCTAssertFalse(spacing.take(viewer: "a", nowMicros: 2))
        XCTAssertFalse(spacing.take(viewer: "b", nowMicros: 3))
    }

    /// 没报编号的页面不管（认不出是不是同一个）；也不占表里的位置。
    func testAPageWithoutANumberIsNeverHeldBack() {
        var spacing = BrowserJoinAskSpacing()
        for _ in 0..<5 { XCTAssertTrue(spacing.take(viewer: "", nowMicros: 0)) }
        XCTAssertEqual(spacing.rememberedCount, 0)
    }

    /// 页面可以每回换一个编号：那样拦不住它，但表不能跟着长。满了先忘掉过了点的，还满就忘掉最早的那个。
    func testOnlySoManyPagesAreRemembered() {
        var spacing = BrowserJoinAskSpacing()
        let limit = BrowserJoinAskSpacing.remembered
        for index in 0..<limit {
            XCTAssertTrue(spacing.take(viewer: "p\(index)", nowMicros: Double(index)))
        }
        XCTAssertEqual(spacing.rememberedCount, limit)

        // 都还没过点：新来的挤掉最早的那个（p0）；别的还记着。
        XCTAssertTrue(spacing.take(viewer: "new", nowMicros: 1_000))
        XCTAssertEqual(spacing.rememberedCount, limit)
        XCTAssertFalse(spacing.take(viewer: "p1", nowMicros: 1_001), "p1 还记着")
        XCTAssertFalse(spacing.take(viewer: "new", nowMicros: 1_002))
        XCTAssertTrue(spacing.take(viewer: "p0", nowMicros: 1_003), "p0 被忘掉了：当它是头一回")

        // 过了五秒再来一个新的：过了点的全忘掉，只剩它。
        XCTAssertTrue(spacing.take(viewer: "later", nowMicros: 6_000_000))
        XCTAssertEqual(spacing.rememberedCount, 1)
    }

    /// 钟往回走了（不该有）：当它到点了，不让一个页面一直欠着。
    func testAClockThatWentBackwardsDoesNotHoldAPageBackForever() {
        var spacing = BrowserJoinAskSpacing()
        XCTAssertTrue(spacing.take(viewer: "p", nowMicros: 10_000_000))
        XCTAssertTrue(spacing.take(viewer: "p", nowMicros: 3_000_000))
        XCTAssertFalse(spacing.take(viewer: "p", nowMicros: 3_000_001), "之后从新的那一下算")
    }

    // MARK: 单个观众会话

    /// 「现在能不能要」由用例说了算；记下会话拿哪个页面编号来问的。
    private final class Turnstile: @unchecked Sendable {
        private let lock = NSLock()
        private var open: Bool
        private var asked: [String] = []
        private var queried: [String] = []

        init(open: Bool) { self.open = open }

        func set(open value: Bool) { lock.withLock { open = value } }
        func take(_ viewer: String) -> Bool {
            lock.withLock {
                queried.append(viewer)
                return open
            }
        }
        func noteAsk(_ why: String) { lock.withLock { asked.append(why) } }
        /// 会话为什么向内容源要了关键帧，按先后。
        var asks: [String] { lock.withLock { asked } }
        /// 会话来问过的页面编号（去重）。
        var pages: Set<String> { lock.withLock { Set(queried) } }
    }

    /// 接收端手里「留着的那一段」，由用例摆；平时没有。
    private final class Kept: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: BrowserJoinBacklog.Segment?
        var segment: BrowserJoinBacklog.Segment? {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
    }

    private struct Viewer {
        let channel = GatedBrowserChannel()
        let inputs = RecordedInputs()
        let kept = Kept()
        let turnstile: Turnstile
        let session: BrowserReceiverSession

        init(mayAsk: Bool) {
            let turnstile = Turnstile(open: mayAsk)
            self.turnstile = turnstile
            let inputs = inputs
            let kept = kept
            let session = BrowserReceiverSession(
                channel: channel,
                format: BrowserReceiverSession.VideoFormat(
                    codec: "h264", descriptionBase64: "", width: 1280, height: 720, fps: 30, name: "t"),
                videoBytes: .annexB, nowMicros: { 0 },
                onKeyframeAsk: { turnstile.noteAsk($0) },
                joinBacklog: { kept.segment }, onBacklogJoin: nil,
                joinAskGate: { turnstile.take($0) })
            self.session = session
            Task { await session.run() }
            Task {
                for await event in session.inputEvents { inputs.record(event) }
                inputs.markFinished()
            }
        }

        /// 浏览器说「准备好了」（页面编号 `page`，`h265` 是它解不解得了 H.265），等会话处理完：格式那一条发出去了
        /// 就是处理完了。
        func ready(
            page: String = "p7", h265: Bool = true, file: StaticString = #filePath, line: UInt = #line
        ) async throws {
            let before = channel.deliveredCount
            channel.push(#"{"type":"ready","decoder":"webcodecs","viewer":"\#(page)","h265":\#(h265)}"#)
            let channel = channel
            try await eventually("格式那一条发出去了", file: file, line: line) {
                channel.deliveredKinds.dropFirst(before).contains("text:format")
            }
            _ = await session.backlogJoins
        }

        /// 送一帧，等会话处理完这一帧。
        func send(_ frame: MediaFrame) async {
            await session.send(frame)
            _ = await session.backlogJoins
        }

        /// 页面说一句话（对表），等会话回了它：回了就是这一句处理完了。
        func ping(_ t0: Int, file: StaticString = #filePath, line: UInt = #line) async throws {
            let before = await session.pongsSent
            channel.push(#"{"type":"ping","t0":\#(t0)}"#)
            let session = session
            try await eventually("回了对表", file: file, line: line) { await session.pongsSent == before + 1 }
        }

        func hangUp(file: StaticString = #filePath, line: UInt = #line) async throws {
            channel.hangUp()
            let inputs = inputs
            try await eventually("输入流收尾", file: file, line: line) { inputs.finished }
        }
    }

    /// 能要的时候和以前一样：说「准备好了」的那一下就要，不算等过。
    func testAJoinThatMayAskDoesSoAtOnce() async throws {
        let viewer = Viewer(mayAsk: true)
        try await viewer.ready()

        XCTAssertEqual(viewer.turnstile.asks, ["join"])
        XCTAssertEqual(viewer.turnstile.pages, ["p7"], "拿它自己报的页面编号去问的")
        let held = await viewer.session.joinKeyframesHeld
        XCTAssertEqual(held, 0)
        try await viewer.hangUp()
        XCTAssertEqual(viewer.inputs.keyframeRequests, 1)
    }

    /// 还不能要（同一个页面刚要过）：先欠着，不向内容源开口；之后每来一帧都看一眼，能要了的那一帧上补上，
    /// 只补一次。
    func testAJoinThatMayNotAskYetWaitsAndAsksOnceItMay() async throws {
        let viewer = Viewer(mayAsk: false)
        try await viewer.ready()
        var held = await viewer.session.joinKeyframesHeld
        XCTAssertEqual(held, 1, "等了一回")
        XCTAssertEqual(viewer.turnstile.asks, [])

        for _ in 0..<5 { await viewer.send(ReviewFrames.delta(100)) }
        XCTAssertEqual(viewer.turnstile.asks, [], "还不能要：来了几帧也不开口")
        XCTAssertEqual(viewer.channel.deliveredKinds.filter { $0 == "delta" }, [], "没有关键帧打头，这几帧不给它")

        viewer.turnstile.set(open: true)
        await viewer.send(ReviewFrames.delta(100))
        XCTAssertEqual(viewer.turnstile.asks, ["join"], "能要了：下一帧上补上")
        for _ in 0..<5 { await viewer.send(ReviewFrames.delta(100)) }
        XCTAssertEqual(viewer.turnstile.asks, ["join"], "只补一次")
        held = await viewer.session.joinKeyframesHeld
        XCTAssertEqual(held, 1, "等过的回数不因为后来补上了而变")

        try await viewer.hangUp()
        XCTAssertEqual(viewer.inputs.keyframeRequests, 1)
    }

    /// 画面静着、没有帧来的时候，页面自己说的话（每两秒一份自报、对表）照样把欠着的那一下带出去。
    func testTheWaitingJoinIsCarriedOutWhenThePageSpeaks() async throws {
        let viewer = Viewer(mayAsk: false)
        try await viewer.ready()
        try await viewer.ping(1)
        XCTAssertEqual(viewer.turnstile.asks, [], "还不能要")

        viewer.turnstile.set(open: true)
        try await viewer.ping(2)
        XCTAssertEqual(viewer.turnstile.asks, ["join"])
        try await viewer.ping(3)
        XCTAssertEqual(viewer.turnstile.asks, ["join"], "只补一次")
        try await viewer.hangUp()
        XCTAssertEqual(viewer.inputs.keyframeRequests, 1)
    }

    /// 欠着的时候关键帧自己来了（别的观众要的、内容源自己出的）：它从这一个接上，欠着的那一下不用再要。
    func testAKeyframeArrivingMeanwhileSettlesTheWaitingJoin() async throws {
        let viewer = Viewer(mayAsk: false)
        try await viewer.ready()
        await viewer.send(ReviewFrames.key(100))
        let channel = viewer.channel
        try await eventually("关键帧给它了") { channel.deliveredKinds.contains("key") }

        viewer.turnstile.set(open: true)
        for _ in 0..<5 { await viewer.send(ReviewFrames.delta(100)) }
        try await viewer.ping(1)
        XCTAssertEqual(viewer.turnstile.asks, [], "已经接上了：一次都没要")
        try await viewer.hangUp()
        XCTAssertEqual(viewer.inputs.keyframeRequests, 0)
    }

    /// 欠着、已经到点能要了，这时来的这一帧正好是关键帧（别的观众要来的、内容源自己出的）：手上这一帧就管用，
    /// 不再向内容源开口——开了口，手机就白白把编码器重建一遍。
    func testAKeyframeInHandOnceTheJoinMayAskIsTakenInsteadOfAsking() async throws {
        let viewer = Viewer(mayAsk: false)
        try await viewer.ready()
        viewer.turnstile.set(open: true)
        await viewer.send(ReviewFrames.key(100))
        let channel = viewer.channel
        try await eventually("关键帧给它了") { channel.deliveredKinds.contains("key") }
        for _ in 0..<3 { await viewer.send(ReviewFrames.delta(100)) }
        XCTAssertEqual(viewer.turnstile.asks, [], "手上这一帧就是关键帧：一次都没要")
        try await viewer.hangUp()
        XCTAssertEqual(viewer.inputs.keyframeRequests, 0)
    }

    /// 欠着的时候来的那个关键帧很大，正好把它的发送队列撑满：它从这一个接上了，随后收不动、又缓过来。这时候该
    /// 要的是「收不动之后」的那一个（`congested`）；早先欠着的「刚连上」那一下在关键帧到的时候就了结了，不跟着
    /// 再冒出来。（收不动的那一段里来的帧都不给它，也不会顺路把欠着的那一下清掉——得在关键帧到的那一刻清。）
    func testAJoinSettledByAKeyframeStaysSettledWhenTheViewerThenFallsBehind() async throws {
        let viewer = Viewer(mayAsk: false)
        try await viewer.ready()
        viewer.channel.block()
        // 1.1 MB 的关键帧：给它了（卡在堵住的通道上）；队列超过 1 MiB，之后来的帧都不给它。
        await viewer.send(ReviewFrames.key(1_100_000))
        let channel = viewer.channel
        try await eventually("关键帧卡在堵住的通道上") { channel.parkedSends == 1 }
        for _ in 0..<5 { await viewer.send(ReviewFrames.delta(100)) }
        let episodes = await viewer.session.congestionEpisodes
        XCTAssertEqual(episodes, 1, "前提：判了一次收不动")
        XCTAssertEqual(viewer.turnstile.asks, [])

        viewer.turnstile.set(open: true)
        viewer.channel.unblock()
        let session = viewer.session
        try await eventually("它把在途的那一条收完了") { session.pendingOutboundBytes == 0 }
        await viewer.send(ReviewFrames.delta(100))
        XCTAssertEqual(viewer.turnstile.asks, ["congested"], "缓过来：只为「收不动之后」要一次")
        try await viewer.hangUp()
        XCTAssertEqual(viewer.inputs.keyframeRequests, 1)
    }

    /// 同一条连接上页面又说了一遍「准备好了」（它换了解码器）：又是一回「刚连上」，还不能要就再等一回。
    func testSayingReadyAgainWhileNotAllowedWaitsAgain() async throws {
        let viewer = Viewer(mayAsk: false)
        try await viewer.ready()
        try await viewer.ready()
        let held = await viewer.session.joinKeyframesHeld
        XCTAssertEqual(held, 2)
        XCTAssertEqual(viewer.turnstile.asks, [])

        viewer.turnstile.set(open: true)
        await viewer.send(ReviewFrames.delta(100))
        XCTAssertEqual(viewer.turnstile.asks, ["join"], "两回欠的是同一个关键帧：补一次")
        try await viewer.hangUp()
        XCTAssertEqual(viewer.inputs.keyframeRequests, 1)
    }

    /// 同一条连接上页面又说了一遍「准备好了」：上一回欠着的那一下不带过来，照这一回的情形重新算。这一回接收端
    /// 手里留着一段、而它播不了这路编码（H.265）：提示它，不为它向内容源开口——要来的还是它播不了的。上一回
    /// 欠着的要是还带着，这一回处理完就把它带出去了。
    func testSayingReadyAgainDropsWhatTheEarlierReadyStillOwed() async throws {
        let viewer = Viewer(mayAsk: false)
        try await viewer.ready(h265: false)
        let held = await viewer.session.joinKeyframesHeld
        XCTAssertEqual(held, 1, "前提：头一回欠着")

        guard case .video(let key) = ReviewFrames.h265(key: true) else { return XCTFail("要的是一帧画面") }
        viewer.kept.segment = BrowserJoinBacklog.Segment(
            frames: [key], through: 1, bytes: key.annexB.count, ageMicros: 0)
        viewer.turnstile.set(open: true)
        try await viewer.ready(h265: false)
        try await viewer.ping(1)
        XCTAssertEqual(viewer.turnstile.asks, [], "这一回手里有留着的一段、它播不了：不要；上一回欠着的不带过来")
        let joins = await viewer.session.backlogJoins
        XCTAssertEqual(joins, 0, "播不了的不算从留着的那一段接上了")
        try await viewer.hangUp()
        XCTAssertEqual(viewer.inputs.keyframeRequests, 0)
    }
}
