import CastLinkCore
import CastLinkPorts
import Foundation
import XCTest

@testable import BrowserReceiver

/// 车机浏览器这一种往诊断里记了什么：观众来去、页面自报的播放情况、收场时的一笔账。
/// 「页面一直在等画面」时要靠这些分清：页面根本没连上来、连上了没给它帧、给了它没解出来、解出来了只是
/// 页面在后台。页面是对端，它报来的东西只取固定的词和夹过范围的数，而且不能它报多少就记多少。
final class BrowserViewerDiagnosticsTests: XCTestCase {
    private final class NoteLog: DiagnosticNotes, @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [DiagnosticNote] = []
        private var heldTopic: String?
        private var held = false
        private let gate = DispatchSemaphore(value: 0)

        func record(_ note: DiagnosticNote) {
            let waits = lock.withLock { () -> Bool in
                guard heldTopic == note.topic else { return false }
                heldTopic = nil
                held = true
                return true
            }
            // 停着的时候占着调用它的那个线程。最多停 2 秒：只有一个线程可用的机器上，用例自己轮不到跑、
            // 也就没人来放行——那种机器上摆不出「记到一半时收场」，到点自己放行，用例照过。
            if waits { _ = gate.wait(timeout: .now() + 2) }
            lock.withLock { recorded.append(note) }
        }

        /// 下一笔这个主题的记录停在「正要记下去」那一步，到 `release()` 为止。
        func holdNext(_ topic: String) { lock.withLock { heldTopic = topic } }
        /// 要停的那一笔已经走到「正要记下去」了。
        var hasHeld: Bool { lock.withLock { held } }
        func release() { gate.signal() }

        var all: [DiagnosticNote] { lock.withLock { recorded } }
        func about(_ topic: String) -> [DiagnosticNote] { all.filter { $0.topic == topic } }
        /// 某个主题下每一笔的字段，写成「名字=值」。
        func lines(_ topic: String) -> [[String]] {
            about(topic).map { $0.fields.map { "\($0.name)=\($0.value)" } }
        }
    }

    private final class Listener: BrowserChannelListener, @unchecked Sendable {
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

    /// 听用例指挥的钟：可以让下一次「挂定时器」停在半路（调用它的线程就停在那里），到 `release()` 为止。
    /// 挂上的定时器从不到点。
    private final class HoldingClock: TimeSource, @unchecked Sendable {
        private struct Token: CancelToken {
            func cancel() {}
        }

        private let lock = NSLock()
        private var holdsNext = false
        private var held = false
        private let gate = DispatchSemaphore(value: 0)

        func now() -> Instant { Instant(nanos: 0) }

        func schedule(after: TimeSpan, _ work: @escaping @Sendable () -> Void) -> CancelToken {
            let waits = lock.withLock { () -> Bool in
                guard holdsNext else { return false }
                holdsNext = false
                held = true
                return true
            }
            // 最多停 2 秒，理由同 `NoteLog.record`。
            if waits { _ = gate.wait(timeout: .now() + 2) }
            return Token()
        }

        func holdNextSchedule() { lock.withLock { holdsNext = true } }
        /// 要停的那一次已经走到「挂定时器」了。
        var hasHeld: Bool { lock.withLock { held } }
        func release() { gate.signal() }
    }

    private struct Rig: Sendable {
        let listener = Listener()
        let clock = ManualMicroClock()
        let notes = NoteLog()
        let inputs = RecordedInputs()
        let session: BrowserMultiViewerSession

        /// - Parameter following: 给了它，画面尺寸跟着观众里最大的窗口走，「等它稳定」的定时器挂在这只钟上。
        init(following: HoldingClock? = nil) {
            let clock = clock
            session = BrowserMultiViewerSession(
                listener: listener, format: .hd1080p30,
                sizing: following == nil ? .fixed : .followsLargestWindow(), clock: following,
                nowMicros: { clock.now }, notes: notes)
            session.start()
            let (session, inputs) = (session, inputs)
            Task {
                for await event in session.inputEvents { inputs.record(event) }
                inputs.markFinished()
            }
        }

        /// 接入一个观众并走到「准备好了」。
        /// - Parameters:
        ///   - window: 它在第一条消息里报的窗口大小（屏幕像素）；不给就不报。
        ///   - decoder: 它走哪条解码路径。
        ///   - page: 它报的页面编号。不给就各用各的（真页面的编号存在浏览器里，一个浏览器一个）：同一个编号
        ///     五秒之内只为「刚连上」要一次关键帧，都用一个编号的话后来的几位要不到。
        ///   - asks: 它一连上会不会当场向内容源要关键帧（同一个页面刚要过的不会）。
        func join(
            window: (width: Int, height: Int)? = nil, decoder: String = "webcodecs", page: String? = nil,
            asks: Bool = true, file: StaticString = #filePath, line: UInt = #line
        ) async throws -> GatedBrowserChannel {
            let channel = GatedBrowserChannel()
            let before = (viewers: session.viewerCount, requests: inputs.keyframeRequests)
            listener.connect(channel)
            try await eventually("观众接入", file: file, line: line) {
                session.viewerCount == before.viewers + 1
            }
            let view = window.map { #","viewW":\#($0.width),"viewH":\#($0.height),"dpr":1"# } ?? ""
            let page = page ?? TestPageNumbers.shared.next()
            channel.push(#"{"type":"ready","decoder":"\#(decoder)","viewer":"\#(page)","h265":true\#(view)}"#)
            if asks {
                try await eventually("观众就绪", file: file, line: line) {
                    inputs.keyframeRequests == before.requests + 1
                }
            }
            // 开场的两条（hello、format）确实送到了再往下：之后堵住通道时，卡在里面的就只会是画面。
            // （走 MSE 的那一路 format 要等第一个关键帧，开场只有 hello。）
            let opening = decoder == "mse" ? 1 : 2
            try await eventually("开场的消息已送达", file: file, line: line) { channel.deliveredCount == opening }
            return channel
        }
    }

    // MARK: 来去

    /// 观众来一个记一笔、走一个记一笔，带着序号和当时在线几个；收场时还连着的记成「这一次收场了」，
    /// 最后一笔总账。
    func testViewersComingAndGoingAreNoted() async throws {
        let rig = Rig()
        let first = try await rig.join()
        let second = try await rig.join()
        XCTAssertEqual(
            rig.notes.lines("browser.viewer.connected"),
            [["viewer=1", "viewers=1"], ["viewer=2", "viewers=2"]])
        // 每位观众一连上就为它向内容源要一个关键帧：是谁、为什么要的当场记一笔（内容源那头每被要一次，
        // 手机就把编码器拆了重建——要了几次得看得见）。
        try await eventually("为两位各要了一次") { rig.notes.about("browser.keyframe.asked").count == 2 }
        XCTAssertEqual(
            rig.notes.lines("browser.keyframe.asked"), [["viewer=1", "why=join"], ["viewer=2", "why=join"]])

        try await rig.session.send(ReviewFrames.key(100))
        try await rig.session.send(ReviewFrames.delta(100))
        try await eventually("两帧都到了第一个观众") { first.deliveredCount >= 4 }

        first.hangUp()
        try await eventually("第一个观众走了") { rig.notes.about("browser.viewer.left").count == 1 }
        XCTAssertEqual(
            rig.notes.lines("browser.viewer.left"),
            [["viewer=1", "viewers=1", "why=closed", "ready=1", "queued=2", "heldBack=0", "congested=0"]])

        await rig.session.teardown()
        XCTAssertEqual(
            rig.notes.lines("browser.viewer.left").last,
            ["viewer=2", "viewers=0", "why=ended", "ready=1", "queued=2", "heldBack=0", "congested=0"])
        XCTAssertEqual(rig.notes.about("browser.viewer.left").count, 2, "每个观众只记一笔")
        XCTAssertEqual(
            rig.notes.lines("browser.receiver.summary"),
            [["viewers=2", "peak=2", "kicked=0", "pictures=2", "reports=0", "farewell=stopped"]])

        await rig.session.teardown()
        XCTAssertEqual(rig.notes.about("browser.receiver.summary").count, 1, "再收一次场不再记")
        _ = second
    }

    /// 一个不停掉线重连的页面，每回都是一位新观众。来、去、自报逐位记只记头 40 位：之后来的照样有画面，只是
    /// 不逐位记了——不然一分钟几百笔，把记录里别的东西冲掉。收场那笔账里来过几位是全数，另写有几位没逐位记。
    func testOnlyTheFirstFortyViewersAreNotedOneByOne() async throws {
        let rig = Rig()
        let limit = BrowserMultiViewerSession.viewersNotedLimit
        XCTAssertEqual(limit, 40)
        for index in 1...(limit + 3) {
            let viewer = try await rig.join()
            // 每位都自报一份：头 40 位的记，之后的不记。
            let fields = #""type":"report","viewer":"v","decoder":"mse","visible":true"#
            viewer.push("{" + fields + #","framesIn":\#(index)}"#)
            viewer.push(#"{"type":"ping","t0":1}"#)
            try await eventually("第 \(index) 位的自报处理过了") {
                viewer.deliveredTexts(ofType: "pong").count == 1
            }
            viewer.hangUp()
            try await eventually("第 \(index) 位走了") { rig.session.viewerCount == 0 }
            if index <= limit {
                try await eventually("第 \(index) 位走的那一笔记下了") {
                    rig.notes.about("browser.viewer.left").count == index
                }
            }
        }
        // 第 41 位起照样服务：再来一位，画面给它。
        let late = try await rig.join()
        try await rig.session.send(ReviewFrames.key(100))
        try await eventually("第 44 位照样收到画面") { late.deliveredVideoKinds == ["key"] }

        XCTAssertEqual(rig.notes.about("browser.viewer.connected").count, limit)
        XCTAssertEqual(rig.notes.about("browser.viewer.connected").last?["viewer"], "\(limit)")
        XCTAssertEqual(rig.notes.about("browser.viewer.report").count, limit)
        await rig.session.teardown()
        XCTAssertEqual(rig.notes.about("browser.viewer.left").count, limit, "第 41 位起走的时候也不记")
        let summary = [
            "viewers=\(limit + 4)", "peak=1", "kicked=0", "pictures=1", "reports=\(limit)",
            "farewell=stopped", "unnoted=4",
        ]
        XCTAssertEqual(rig.notes.lines("browser.receiver.summary"), [summary])
    }

    /// 走 MSE 的观众要定时的关键帧（缓冲只能在关键帧处清）。为它要过几次、到点了因为画面已经压细而先没要的
    /// 有几回，走的那一笔里记着（`keyAsked` / `keyHeld`）——真机记录里就靠它看「隔几秒糊一下」还有没有。
    /// 没要过也没等过的（看得短的、走 WebCodecs 的）没有这两项。页面自己开口要的（要跳到最新、离上一个关键帧
    /// 又太远的时候）应了几次另记一项 `keyWanted`。
    func testKeyframesAskedHeldAndWantedAreNotedWhenAnMSEViewerLeaves() async throws {
        let rig = Rig()
        let channel = try await rig.join(window: (1280, 720), decoder: "mse")
        let fine = H264Fixtures.video(H264Fixtures.annexB([H264Fixtures.deltaPhoneQP10]), keyframe: false)
        let moving = H264Fixtures.video(H264Fixtures.annexB([H264Fixtures.deltaPhoneQP36]), keyframe: false)
        try await rig.session.send(H264Fixtures.video(H264Fixtures.keyframePhone, keyframe: true))
        let requests = rig.inputs.keyframeRequests
        // 30 帧每秒：周期 120 帧。画面压得细，到点了先不要。
        for _ in 0..<130 { try await rig.session.send(fine) }
        // 动起来的那一帧：要。
        try await rig.session.send(moving)
        try await eventually("画面一动，定时的那个关键帧要了") { rig.inputs.keyframeRequests == requests + 1 }

        // 它自己再开口要一个（要跳到最新的时候）：应一次，另记一项。
        channel.push(#"{"type":"keyframe"}"#)
        try await eventually("页面要的那一个也要了") { rig.inputs.keyframeRequests == requests + 2 }

        channel.hangUp()
        try await eventually("它走了") { rig.notes.about("browser.viewer.left").count == 1 }
        let left = try XCTUnwrap(rig.notes.about("browser.viewer.left").first)
        XCTAssertEqual([left["keyAsked"], left["keyHeld"], left["keyWanted"]], ["1", "1", "1"])
        XCTAssertEqual(left.fields.suffix(3).map(\.name), ["keyAsked", "keyHeld", "keyWanted"], "这几项排在最后")
        XCTAssertEqual(left["window"], "1280x720", "它报过窗口：那一项排在这几项前面")
        await rig.session.teardown()
    }

    /// 一份自报都没发过的观众，走的那一笔里没有「收到 / 放出」这两项——不是 0，是不知道。
    func testAViewerThatNeverReportedLeavesWithoutFrameCounts() async throws {
        let rig = Rig()
        let channel = try await rig.join()
        channel.hangUp()
        try await eventually("它走了") { rig.notes.about("browser.viewer.left").count == 1 }
        let left = try XCTUnwrap(rig.notes.about("browser.viewer.left").first)
        XCTAssertNil(left["received"])
        XCTAssertNil(left["shown"])
        XCTAssertEqual(rig.session.viewerCount, 0)
        await rig.session.teardown()
    }

    /// 走的那一笔里带着它最近一次报的窗口，按屏幕像素（页面报的窗口 × 设备像素比）：车机的屏和电脑分得开。
    /// 画面跟不跟窗口走都记（这里的会话是不跟的那一种）；后报的盖掉先报的；一次都没报过的（老页面）没有这一项；
    /// 页面乱报的数是夹过范围的。
    func testTheWindowAViewerLastReportedIsNotedWhenItLeaves() async throws {
        let rig = Rig()
        func lastLeft(_ count: Int, _ what: String) async throws -> DiagnosticNote {
            try await eventually(what) { rig.notes.about("browser.viewer.left").count == count }
            return try XCTUnwrap(rig.notes.about("browser.viewer.left").last)
        }

        // 头一条消息里带着窗口，之后的自报里换了一个（设备像素比 1.5）：记后一个。
        let resized = try await rig.join(window: (1908, 1344))
        resized.push(
            #"{"type":"report","viewer":"v","decoder":"webcodecs","framesIn":3,"framesShown":3,"#
                + #""viewW":800,"viewH":450,"dpr":1.5}"#)
        try await eventually("那一份自报记了") { rig.notes.about("browser.viewer.report").count == 1 }
        resized.hangUp()
        var left = try await lastLeft(1, "换过窗口的那一位走了")
        XCTAssertEqual(left["window"], "1200x675")
        XCTAssertEqual(left.fields.suffix(2).map(\.name), ["decoder", "window"], "排在自报的那几项后面")

        // 只在头一条消息里报过的：没有自报的那几项，窗口照记。
        let steady = try await rig.join(window: (1280, 720))
        steady.hangUp()
        left = try await lastLeft(2, "只报过一次的那一位走了")
        XCTAssertEqual(left["window"], "1280x720")
        XCTAssertNil(left["received"])

        // 一次都没报过窗口的（老页面）：没有这一项——不是 0x0，是不知道。
        let old = try await rig.join()
        old.push(#"{"type":"report","viewer":"v","decoder":"webcodecs","framesIn":3,"framesShown":3}"#)
        try await eventually("老页面的自报记了") { rig.notes.about("browser.viewer.report").count == 2 }
        old.hangUp()
        left = try await lastLeft(3, "老页面走了")
        XCTAssertNil(left["window"])
        XCTAssertEqual(left["received"], "3")

        // 乱报的：边长封在 16384，像素比不在 0.25…8 之间的按 1 算。
        let wild = try await rig.join()
        wild.push(
            #"{"type":"report","viewer":"v","decoder":"webcodecs","framesIn":1,"framesShown":1,"#
                + #""viewW":1e12,"viewH":5,"dpr":50}"#)
        try await eventually("乱报的那一份记了") { rig.notes.about("browser.viewer.report").count == 3 }
        wild.hangUp()
        left = try await lastLeft(4, "乱报的那一位走了")
        XCTAssertEqual(left["window"], "16384x5")
        XCTAssertEqual(rig.session.trackedViewerWindowCount, 0, "走了的不留着：不跟着来来去去越攒越多")

        // 收场时还连着的那一位：那一笔是收场替它记的，窗口照带；之后也不留着。
        let staying = try await rig.join(window: (1024, 600))
        XCTAssertEqual(rig.session.trackedViewerWindowCount, 1)
        await rig.session.teardown()
        left = try await lastLeft(5, "收场时还连着的那一位")
        XCTAssertEqual([left["why"], left["window"]], ["ended", "1024x600"])
        try await eventually("它的任务走完之后也摘掉了") { rig.session.trackedViewerWindowCount == 0 }
        _ = staying
    }

    /// 没说「准备好了」就走的观众：一帧都不会给它，记录里看得出来。
    func testAViewerThatLeavesBeforeItIsReadyIsNotedAsSuch() async throws {
        let rig = Rig()
        let channel = GatedBrowserChannel()
        rig.listener.connect(channel)
        try await eventually("观众接入") { rig.session.viewerCount == 1 }
        try await rig.session.send(ReviewFrames.key(100))
        channel.hangUp()
        try await eventually("它走了") { rig.notes.about("browser.viewer.left").count == 1 }
        XCTAssertEqual(
            rig.notes.lines("browser.viewer.left"),
            [["viewer=1", "viewers=0", "why=closed", "ready=0", "queued=0", "heldBack=0", "congested=0"]])
        await rig.session.teardown()
    }

    /// 观众不收数据、卡了十秒以上，被我们断开：记成 `stalled`，和它自己关页面分得开；总账里算一个。
    func testAViewerThatCannotKeepUpIsNotedAsStalled() async throws {
        let rig = Rig()
        let stuck = try await rig.join()
        stuck.block()
        try await rig.session.send(ReviewFrames.key(20_000))
        // 等头一帧确实交给了网络（卡在堵住的通道上）再灌其余的：不然一批大帧瞬间涌到、发送任务还没取走
        // 任何一条，拥塞门会当成「没有东西在等对端收」直接恢复，后面等不到「卡了十秒」。
        try await eventually("头一帧卡在堵住的通道上") { stuck.parkedSends == 1 }
        for _ in 0..<120 { try await rig.session.send(ReviewFrames.delta(20_000)) }
        rig.clock.advance(seconds: 11)
        try await rig.session.send(ReviewFrames.delta(100))
        try await eventually("它被断开，记了一笔") { rig.notes.about("browser.viewer.left").count == 1 }

        let left = try XCTUnwrap(rig.notes.about("browser.viewer.left").first)
        XCTAssertEqual(left["why"], "stalled")
        XCTAssertGreaterThan(left["heldBack"].flatMap(Int.init) ?? 0, 0, "收不动的那一段有帧没给它")
        XCTAssertGreaterThan(left["congested"].flatMap(Int.init) ?? 0, 0)
        await rig.session.teardown()
        XCTAssertEqual(rig.notes.about("browser.receiver.summary").first?["kicked"], "1")
    }

    /// 收得慢的观众十秒里第二回缓过来：不为它向内容源要关键帧，让它停着等。「要了关键帧」的记录里它名下只有
    /// 头一回那一笔；走的时候记下它等过几回（`keyWaited`，没等过的没有这一项）。
    func testAViewerMadeToWaitForItsKeyframeHasThatNotedWhenItLeaves() async throws {
        let rig = Rig()
        let slow = try await rig.join()
        for episode in 1...2 {
            slow.block()
            try await rig.session.send(ReviewFrames.key(20_000))
            try await eventually("第 \(episode) 回：头一帧卡在堵住的通道上") { slow.parkedSends == 1 }
            for _ in 0..<120 { try await rig.session.send(ReviewFrames.delta(20_000)) }
            slow.unblock()
            try await eventually("第 \(episode) 回：它把在途的那一条收完了") {
                rig.session.liveStats?.backlog == .bytes(0)
            }
            rig.clock.advance(seconds: 3)
            try await rig.session.send(ReviewFrames.delta(100))
            if episode == 1 {
                try await eventually("头一回缓过来，当场为它要") {
                    rig.notes.lines("browser.keyframe.asked").contains(["viewer=1", "why=congested"])
                }
            }
        }
        slow.hangUp()
        try await eventually("它走了，记了一笔") { rig.notes.about("browser.viewer.left").count == 1 }

        let left = try XCTUnwrap(rig.notes.about("browser.viewer.left").first)
        XCTAssertEqual(left["congested"], "2")
        XCTAssertEqual(left["keyWaited"], "1", "第二回离头一回才 3 秒：没要，等着")
        XCTAssertEqual(
            rig.notes.lines("browser.keyframe.asked"),
            [["viewer=1", "why=join"], ["viewer=1", "why=congested"]])
        await rig.session.teardown()
    }

    /// 同一个页面掉线重连：五秒之内第二回连上不再为它向内容源要关键帧（内容源是车载界面时每要一次所有观众的
    /// 画面都糊一下），让它等着；满五秒后的下一帧上补上。「要了关键帧」的记录里头一回、补上的那一回各一笔；
    /// 第二位走的时候记下它等过（`joinWaited`）。别的页面不受影响。
    func testAPageThatReconnectsWithinFiveSecondsWaitsForItsJoinKeyframe() async throws {
        let rig = Rig()
        let first = try await rig.join(page: "car-screen")
        XCTAssertEqual(rig.notes.lines("browser.keyframe.asked"), [["viewer=1", "why=join"]])
        first.hangUp()
        try await eventually("头一回走了") { rig.notes.about("browser.viewer.left").count == 1 }
        XCTAssertNil(rig.notes.about("browser.viewer.left").first?["joinWaited"], "头一回没等过")

        rig.clock.advance(seconds: 1)
        let again = try await rig.join(page: "car-screen", asks: false)
        try await eventually("第二回的开场两条送到了") { again.deliveredCount == 2 }
        // 另一个页面这时候连上：照常当场要。
        _ = try await rig.join(page: "phone-browser")
        XCTAssertEqual(
            rig.notes.lines("browser.keyframe.asked"),
            [["viewer=1", "why=join"], ["viewer=3", "why=join"]],
            "同一个页面的第二回没要；另一个页面的要了")

        // 离头一回才四秒：来了帧也不要（记录是当场记的，没记就是没要）。
        rig.clock.advance(seconds: 3)
        try await rig.session.send(ReviewFrames.delta(100))
        XCTAssertEqual(rig.notes.lines("browser.keyframe.asked").count, 2, "还差一秒满五秒")

        // 满五秒：下一帧上补上。
        rig.clock.advance(seconds: 1)
        try await rig.session.send(ReviewFrames.delta(100))
        try await eventually("补上了") { rig.inputs.keyframeRequests == 3 }
        XCTAssertEqual(
            rig.notes.lines("browser.keyframe.asked"),
            [["viewer=1", "why=join"], ["viewer=3", "why=join"], ["viewer=2", "why=join"]])

        again.hangUp()
        try await eventually("第二回走了") { rig.notes.about("browser.viewer.left").count == 2 }
        let left = try XCTUnwrap(rig.notes.about("browser.viewer.left").last)
        XCTAssertEqual(left["viewer"], "2")
        XCTAssertEqual(left["joinWaited"], "1")
        await rig.session.teardown()
    }

    /// 上一条的对照：同一个页面隔了五秒以上才重连，第二回照常当场要，走的时候没有 `joinWaited`。
    func testAPageThatReconnectsAfterFiveSecondsAsksAtOnce() async throws {
        let rig = Rig()
        let first = try await rig.join(page: "car-screen")
        first.hangUp()
        try await eventually("头一回走了") { rig.notes.about("browser.viewer.left").count == 1 }

        rig.clock.advance(seconds: 5)
        let again = try await rig.join(page: "car-screen")
        XCTAssertEqual(
            rig.notes.lines("browser.keyframe.asked"), [["viewer=1", "why=join"], ["viewer=2", "why=join"]])
        again.hangUp()
        try await eventually("第二回走了") { rig.notes.about("browser.viewer.left").count == 2 }
        XCTAssertNil(rig.notes.about("browser.viewer.left").last?["joinWaited"])
        await rig.session.teardown()
    }

    /// 太久没有任何动静、被监听口关掉的观众（设备关了机、走出了网络的那种）：记成 `silent`，和它自己关页面
    /// （`closed`）分得开。
    func testAViewerClosedForSilenceIsNotedAsSilent() async throws {
        let rig = Rig()
        let gone = try await rig.join()
        let stays = try await rig.join()
        gone.goSilent()
        try await eventually("没动静的那一位走了，记了一笔") { rig.notes.about("browser.viewer.left").count == 1 }
        stays.hangUp()
        try await eventually("自己关页面的那一位也走了") { rig.notes.about("browser.viewer.left").count == 2 }
        XCTAssertEqual(rig.notes.about("browser.viewer.left").map { $0["why"] }, ["silent", "closed"])
        XCTAssertEqual(rig.session.liveStats?.viewers, 0)
        await rig.session.teardown()
    }

    /// 没被晾着等过关键帧的观众，走的那一笔里没有 `keyWaited`。
    func testAViewerThatNeverWaitedHasNoWaitNoted() async throws {
        let rig = Rig()
        let viewer = try await rig.join()
        try await rig.session.send(ReviewFrames.key(100))
        viewer.hangUp()
        try await eventually("它走了，记了一笔") { rig.notes.about("browser.viewer.left").count == 1 }
        XCTAssertNil(rig.notes.about("browser.viewer.left").first?["keyWaited"])
        await rig.session.teardown()
    }

    // MARK: 页面自报

    /// 页面自报：头一份记一笔；之后只在要紧的几项变了时再记——收到第一帧、放出第一帧、出了第一个错、
    /// 切到后台。帧数接着涨不记。
    func testAViewerReportIsNotedWhenSomethingThatMattersChanges() async throws {
        let rig = Rig()
        let channel = try await rig.join()
        /// 页面的一份自报。`playing` 为真时带上编码和尺寸（出了画面之后页面才报这两项）。
        func report(visible: Bool = true, playing: Bool = true, received: Int, shown: Int, errors: Int = 0) {
            var fields = [
                #""type":"report""#, #""viewer":"v""#, #""decoder":"webcodecs""#, #""secure":true"#,
                #""visible":\#(visible)"#, #""framesIn":\#(received)"#, #""framesShown":\#(shown)"#,
                #""audio":"none""#, #""errors":\#(errors)"#,
            ]
            if playing { fields += [#""codec":"avc1.64002A""#, #""width":1920"#, #""height":1080"#] }
            channel.push("{" + fields.joined(separator: ",") + "}")
        }
        func noted(_ count: Int, _ what: String) async throws {
            try await eventually(what) { rig.notes.about("browser.viewer.report").count == count }
        }

        report(playing: false, received: 0, shown: 0)
        try await noted(1, "头一份记了")
        report(received: 5, shown: 0)
        try await noted(2, "收到第一帧记了")
        report(received: 60, shown: 0)
        report(received: 90, shown: 3)
        try await noted(3, "放出第一帧记了（中间那份只是帧数涨了，不记）")
        report(received: 120, shown: 30, errors: 1)
        try await noted(4, "出了第一个错记了")
        report(visible: false, received: 150, shown: 30, errors: 4)
        try await noted(5, "切到后台记了")

        let lines = rig.notes.lines("browser.viewer.report")
        XCTAssertEqual(
            lines.first,
            [
                "viewer=1", "decoder=webcodecs", "secure=1", "visible=1", "codec=none", "size=0x0",
                "received=0", "shown=0", "audio=none", "errors=0",
            ])
        XCTAssertEqual(
            lines.last,
            [
                "viewer=1", "decoder=webcodecs", "secure=1", "visible=0", "codec=h264", "size=1920x1080",
                "received=150", "shown=30", "audio=none", "errors=4",
            ])
        XCTAssertEqual(
            lines.map { $0[6] }, ["received=0", "received=5", "received=90", "received=120", "received=150"])
        await rig.session.teardown()
        XCTAssertEqual(rig.notes.about("browser.receiver.summary").first?["reports"], "5")
        // 它走的那一笔带着它最近一份自报里的帧数：最后到底放出来没有，看这里。
        let left = try XCTUnwrap(rig.notes.about("browser.viewer.left").first)
        XCTAssertEqual([left["received"], left["shown"]], ["150", "30"])
    }

    /// 页面多报一个数：按帧到的间隔，屏上最多画得下几帧（`fit`）。自报那一笔和它走的那一笔里都带着，走的那一笔
    /// 另带着它走的哪条解码路径（`decoder`）——「放出来的比收到的少」是本来就画不下、还是浏览器收到了没画，
    /// 要这两样才分得出。这个数不会比收到的多（多了夹回来）。不报这一项的老页面，两笔里都没有 `fit`，解码路径
    /// 照样有。
    func testHowManyFramesCouldHaveBeenShownIsNotedWithTheDecoderWhenAViewerLeaves() async throws {
        let rig = Rig()
        /// 前面推给它的都处理完了：后面跟一条心跳，等到回应。
        func settled(_ channel: GatedBrowserChannel, _ what: String) async throws {
            let pongs: @Sendable () -> Int = {
                channel.delivered.filter { message in
                    guard case .text(let data) = message else { return false }
                    return String(decoding: data, as: UTF8.self).contains("pong")
                }.count
            }
            let before = pongs()
            channel.push(#"{"type":"ping","t0":1}"#)
            try await eventually(what) { pongs() > before }
        }

        let channel = try await rig.join(decoder: "mse")
        channel.push(
            #"{"type":"report","viewer":"v","decoder":"mse","framesIn":300,"framesShown":250,"framesFit":298}"#
        )
        try await eventually("头一份记了") { rig.notes.about("browser.viewer.report").count == 1 }
        XCTAssertEqual(
            rig.notes.lines("browser.viewer.report").first?.suffix(3), ["audio=none", "errors=0", "fit=298"])
        // 后来的一份只是帧数涨了，不另记；它报的「画得下」比收到的还多，夹回来。
        channel.push(
            #"{"type":"report","viewer":"v","decoder":"mse","framesIn":600,"framesShown":500,"framesFit":9999}"#
        )
        try await settled(channel, "后一份处理完了")
        channel.hangUp()
        try await eventually("它走了") { rig.notes.about("browser.viewer.left").count == 1 }
        XCTAssertEqual(
            rig.notes.lines("browser.viewer.left").first?.suffix(4),
            ["received=600", "shown=500", "fit=600", "decoder=mse"])

        // 老页面：不报这一项。
        let old = try await rig.join(decoder: "webcodecs")
        old.push(#"{"type":"report","viewer":"v","decoder":"webcodecs","framesIn":40,"framesShown":40}"#)
        try await eventually("它的头一份记了") { rig.notes.about("browser.viewer.report").count == 2 }
        XCTAssertNil(rig.notes.about("browser.viewer.report").last?["fit"])
        old.hangUp()
        try await eventually("它也走了") { rig.notes.about("browser.viewer.left").count == 2 }
        XCTAssertEqual(
            rig.notes.lines("browser.viewer.left").last?.suffix(3),
            ["received=40", "shown=40", "decoder=webcodecs"])
        await rig.session.teardown()
    }

    /// 页面报来的东西不原样进诊断：不认得的词写成 `other`，数夹到说得通的范围里，它报的出错文字、
    /// 状态栏那行字、它给自己起的编号一个字都不出现。
    func testWhatThePageSaysIsNotCopiedIntoTheDiagnostics() async throws {
        let rig = Rig()
        let channel = try await rig.join()
        let smuggled = "secret-from-the-page"
        let fields = [
            #""type":"report""#, #""viewer":"\#(smuggled)""#, #""decoder":"\#(smuggled)""#,
            #""secure":false"#, #""visible":true"#, #""codec":"\#(smuggled)""#, #""width":-5"#,
            #""height":99999999"#, #""framesIn":-1"#, #""framesShown":9999999999999"#,
            #""audio":"\#(smuggled)""#, #""errors":123456789"#, #""lastError":"\#(smuggled)""#,
            #""status":"\#(smuggled)""#,
        ]
        channel.push("{" + fields.joined(separator: ",") + "}")
        try await eventually("记了一笔") { rig.notes.about("browser.viewer.report").count == 1 }
        XCTAssertEqual(
            rig.notes.lines("browser.viewer.report"),
            [
                [
                    "viewer=1", "decoder=other", "secure=0", "visible=1", "codec=other", "size=0x16384",
                    "received=0", "shown=1000000000", "audio=other", "errors=1000000",
                ]
            ])
        await rig.session.teardown()
        for note in rig.notes.all {
            for field in note.fields {
                XCTAssertFalse(field.value.contains(smuggled), "\(note.topic) \(field.name)")
                XCTAssertNotNil(
                    field.value.range(of: "^[a-z0-9]+$", options: .regularExpression),
                    "\(note.topic) \(field.name)=\(field.value)：只该是小写的词或数")
            }
        }
    }

    /// 页面每一份自报都「变了」（来回切前后台），报得再勤，一个观众也只记有限的几笔。
    func testAChattyPageCannotFloodTheDiagnostics() async throws {
        let rig = Rig()
        let channel = try await rig.join()
        for index in 0..<200 {
            let visible = index % 2 == 0
            channel.push(
                #"{"type":"report","viewer":"v","decoder":"mse","visible":\#(visible),"framesIn":\#(index)}"#)
        }
        channel.push(#"{"type":"ping","t0":1}"#)
        try await eventually("200 份自报都处理完了（后面那条心跳有了回应）") {
            channel.delivered.contains { message in
                guard case .text(let data) = message else { return false }
                return String(decoding: data, as: UTF8.self).contains("pong")
            }
        }
        XCTAssertEqual(rig.notes.about("browser.viewer.report").count, ViewerReportTrace.limit)
        await rig.session.teardown()
        // 记满之后的那些自报没有再记，但它最后报的帧数还是带在它走的那一笔里。
        XCTAssertEqual(rig.notes.about("browser.viewer.left").first?["received"], "199")
        XCTAssertEqual(
            rig.notes.about("browser.receiver.summary").first?["reports"], "\(ViewerReportTrace.limit)")
    }

    // MARK: 先后

    /// 一个观众走的那一笔正记到一半（已经定下归它那一头记、还没记下去）时收场，而且这一笔记得慢——
    /// 慢过了收场等「正在走的观众」的时限（250 毫秒）：收场那笔账还是排在它后面，`teardown` 返回时两笔
    /// 都在。不能账先记了、甚至 `teardown` 都返回了，人走的那一笔才落下来。
    /// （时限之内的那一种由下一条盯着；这一条盯的是时限过了之后靠什么守先后：两头记的时候一次只记一笔。）
    func testAViewerLeavingJustAsTheCastEndsIsNotedBeforeTheSummary() async throws {
        let rig = Rig()
        let viewer = try await rig.join()
        rig.notes.holdNext("browser.viewer.left")
        viewer.hangUp()
        try await eventually("它走的那一笔停在「正要记下去」") { rig.notes.hasHeld }
        // 放行不靠这条用例自己的任务：收场那一头是等在这一笔后面的，等的时候占着一个线程。
        let notes = rig.notes
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.4) { notes.release() }
        await rig.session.teardown()
        XCTAssertEqual(
            Array(rig.notes.all.map(\.topic).suffix(2)), ["browser.viewer.left", "browser.receiver.summary"])
        XCTAssertEqual(rig.notes.about("browser.viewer.left").first?["why"], "closed", "是它自己走的")
    }

    /// 收场前一刻自己走掉的观众：它已经不在在线的里面了，「走了」那一笔还没记下去（正要去取它的账）。
    /// 收场等它记完，总账排在它后面，`teardown` 返回时它那一笔已经在了。
    ///
    /// 让它停在「摘掉之后、取账之前」的办法：两个观众窗口一大一小，画面尺寸跟着大的走；大的走了要重新
    /// 定尺寸、去挂「等它稳定」的定时器——那一步正好在摘掉和取账之间，用例的钟让它停在那里。
    func testAViewerThatLeftJustBeforeTheCastEndsIsNotedBeforeTheSummary() async throws {
        let clock = HoldingClock()
        let rig = Rig(following: clock)
        let large = try await rig.join(window: (1920, 1080))
        let small = try await rig.join(window: (800, 450))
        clock.holdNextSchedule()
        large.hangUp()
        try await eventually("大窗口的观众摘掉了，停在重新定尺寸那一步") { clock.hasHeld }
        XCTAssertEqual(rig.session.viewerCount, 1, "它已经不在在线的里面")
        XCTAssertEqual(rig.notes.about("browser.viewer.left").count, 0, "它那一笔还没记")

        // 放行不靠这条用例自己的任务（理由同上一条）。
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { clock.release() }
        await rig.session.teardown()
        // 两位谁先记下去说不准（另一位的任务被收场取消之后也会自己去记，可能比停着的这一位先到）；
        // 要守的是：两笔都在总账前面，各记各的走法。
        XCTAssertEqual(
            Set(rig.notes.lines("browser.viewer.left").map { Array($0.prefix(3)) }),
            [["viewer=1", "viewers=1", "why=closed"], ["viewer=2", "viewers=0", "why=ended"]],
            "自己走掉的那一位记的是它自己走的，另一位记的是收场了")
        XCTAssertEqual(rig.notes.about("browser.viewer.left").count, 2, "每位只记一笔")
        XCTAssertEqual(rig.notes.all.last?.topic, "browser.receiver.summary", "总账在最后")
        _ = small
    }

    /// 正在走的那一位卡住了（这里让它一直停在重新定尺寸那一步）：收场不被它拖死，等够时限就照常记完
    /// 总账、返回；它那一笔之后才落下来——晚到，但没丢，记的还是它自己走的。
    func testACastEndingIsNotHeldUpByAViewerStuckOnItsWayOut() async throws {
        let clock = HoldingClock()
        let rig = Rig(following: clock)
        let large = try await rig.join(window: (1920, 1080))
        let small = try await rig.join(window: (800, 450))
        clock.holdNextSchedule()
        large.hangUp()
        try await eventually("大窗口的观众摘掉了，停在重新定尺寸那一步") { clock.hasHeld }

        await rig.session.teardown()
        XCTAssertEqual(
            rig.notes.lines("browser.viewer.left").map { Array($0.prefix(3)) },
            [["viewer=2", "viewers=0", "why=ended"]], "卡住的那一位还没记；收场没有等到它放行")
        XCTAssertEqual(rig.notes.all.last?.topic, "browser.receiver.summary")

        clock.release()
        try await eventually("卡住的那一位放行之后，它那一笔落下来") {
            rig.notes.about("browser.viewer.left").count == 2
        }
        XCTAssertEqual(
            rig.notes.lines("browser.viewer.left").last.map { Array($0.prefix(3)) },
            ["viewer=1", "viewers=1", "why=closed"])
        XCTAssertEqual(rig.notes.about("browser.receiver.summary").count, 1)
        _ = small
    }

    /// 收场已经开始了才连上来的观众不收：不上名单、不记「来了」、不给它发东西，收场那笔总账还是最后一笔。
    /// 收进来的话，告别的名单里没有它、收场替大家记的那一轮里也没有它，它「来了」「走了」那两笔会落在总账后面。
    ///
    /// 摆法：在线的那一位收不动数据，收场就在「和它告别」那一步停满时限（250 毫秒）；这段工夫里连一位新的上来。
    /// 新的那一位轮到得再晚（收场都走完了），结果也一样是不收。
    func testAViewerArrivingAfterTheCastStartedEndingIsNotTakenIn() async throws {
        let rig = Rig()
        let stuck = try await rig.join()
        stuck.block()
        let session = rig.session
        let ending = Task { await session.teardown() }
        try await eventually("收场走到和在线的那一位告别：那一条卡在发送上") { stuck.parkedSends >= 1 }

        let late = GatedBrowserChannel()
        rig.listener.connect(late)
        await ending.value
        stuck.unblock()
        try await eventually("原来那一位走了") { rig.session.viewerCount == 0 }

        XCTAssertEqual(
            rig.notes.lines("browser.viewer.connected"), [["viewer=1", "viewers=1"]], "后来的那一位不记「来了」")
        XCTAssertEqual(rig.notes.about("browser.viewer.left").count, 1, "也就没有它「走了」那一笔")
        XCTAssertEqual(rig.notes.all.last?.topic, "browser.receiver.summary", "总账是最后一笔")
        XCTAssertEqual(rig.notes.about("browser.receiver.summary").first?["viewers"], "1", "总账里来过的只有一位")
        XCTAssertEqual(late.deliveredCount, 0, "没给它发过东西")
        XCTAssertEqual(rig.session.trackedViewerTaskCount, 0)
    }

    /// 页面的一份自报正记到一半时收场：这一笔、它走的那一笔、收场那笔账，按这个先后落下来。
    func testAReportBeingNotedJustAsTheCastEndsComesBeforeTheViewerLeavingAndTheSummary() async throws {
        let rig = Rig()
        let viewer = try await rig.join()
        rig.notes.holdNext("browser.viewer.report")
        viewer.push(#"{"type":"report","viewer":"v","decoder":"mse","framesIn":3}"#)
        try await eventually("这份自报停在「正要记下去」") { rig.notes.hasHeld }
        let notes = rig.notes
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { notes.release() }
        await rig.session.teardown()
        XCTAssertEqual(
            Array(rig.notes.all.map(\.topic).suffix(3)),
            ["browser.viewer.report", "browser.viewer.left", "browser.receiver.summary"])
        XCTAssertEqual(rig.notes.about("browser.viewer.left").first?["received"], "3")
    }

    /// 不给诊断记录的地方：什么都不记，观众的自报照常交给外面的回调。
    func testWithoutNotesReportsStillReachTheCallback() async throws {
        let listener = Listener()
        let seen = NoteLog()
        let session = BrowserMultiViewerSession(
            listener: listener, format: .hd1080p30, nowMicros: { 0 },
            onViewerReport: { seen.record(DiagnosticNote("seen", ["decoder": $0.decoder])) })
        session.start()
        let channel = GatedBrowserChannel()
        listener.connect(channel)
        try await eventually("观众接入") { session.viewerCount == 1 }
        channel.push(#"{"type":"report","viewer":"v","decoder":"mse"}"#)
        try await eventually("自报交到回调") { seen.all.count == 1 }
        XCTAssertEqual(seen.all.first?["decoder"], "mse")
        await session.teardown()
    }
}
