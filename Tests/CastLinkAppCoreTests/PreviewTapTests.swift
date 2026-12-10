import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CastLinkAppCore

/// 给手机上的预览的取帧口（`PreviewTap`）：没人订时不动画面，订上从带齐参数集的关键帧起，跟不上就丢到下一个
/// 关键帧，从不让交帧的那一头等。
final class PreviewTapTests: XCTestCase {
    // MARK: 造码流

    private static let code = Data([0, 0, 0, 1])
    /// H.264 的几种单元（内容是编的，只有头一个字节——类型——是真的）。
    private static let sps = Data([0x67, 0x64, 0x00, 0x2A])
    private static let pps = Data([0x68, 0xEE, 0x3C])
    private static func idr(_ mark: UInt8) -> Data { Data([0x65, 0x88, mark]) }
    private static func slice(_ mark: UInt8) -> Data { Data([0x41, 0x9A, mark]) }

    private static func unit(_ nals: Data...) -> Data {
        nals.reduce(into: Data()) { out, nal in
            out.append(code)
            out.append(nal)
        }
    }

    /// 只有参数集的那一条（模拟开流先单独发参数集）。
    private static let configuration = VideoFrame(
        codec: .h264, annexB: unit(sps, pps), ptsNanos: 0, keyframe: false)
    /// 不内联参数集的关键帧（测试补齐逻辑用的样例帧）。
    private static func bareKeyframe(_ mark: UInt8) -> VideoFrame {
        VideoFrame(codec: .h264, annexB: unit(idr(mark)), ptsNanos: Int64(mark), keyframe: true)
    }
    /// 自己带齐参数集的关键帧（编码器出的是这样）。
    private static func fullKeyframe(_ mark: UInt8) -> VideoFrame {
        VideoFrame(codec: .h264, annexB: unit(sps, pps, idr(mark)), ptsNanos: Int64(mark), keyframe: true)
    }
    private static func delta(_ mark: UInt8) -> VideoFrame {
        VideoFrame(codec: .h264, annexB: unit(slice(mark)), ptsNanos: Int64(mark), keyframe: false)
    }
    /// 补齐了参数集的关键帧该是什么样：记着的参数集在前，原来的字节在后。
    private static func completed(_ frame: VideoFrame) -> VideoFrame {
        VideoFrame(
            codec: frame.codec, annexB: unit(sps, pps) + frame.annexB, ptsNanos: frame.ptsNanos,
            keyframe: true)
    }

    /// 像界面那样一直取着的一位：取到的按先后记下。
    private final class Watcher: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [PreviewEvent] = []
        private var done = false
        private var task: Task<Void, Never>?

        init(_ stream: AsyncStream<PreviewEvent>) {
            task = Task { [weak self] in
                for await event in stream { self?.lock.withLock { self?.seen.append(event) } }
                self?.lock.withLock { self?.done = true }
            }
        }

        var events: [PreviewEvent] { lock.withLock { seen } }
        var isFinished: Bool { lock.withLock { done } }
        func cancel() { task?.cancel() }
    }

    private func lines(_ notes: RecordingNotes) -> [String] {
        notes.notes(about: "cast.preview").map { note in
            note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
        }
    }

    // MARK: 用例

    /// 订上的时候码流已经走了一段：之前的增量帧不给，等到关键帧——本用例模拟不带参数集的关键帧，把开头记下的
    /// 那一份补在前面——之后的增量帧原样给。
    func testAViewerStartsAtAKeyframeCompletedWithTheParameterSetsSeenEarlier() async throws {
        let tap = PreviewTap()
        let feed = tap.beginStream()
        // 没人订：参数集记下，画面不留。
        feed.offer(Self.configuration)
        feed.offer(Self.bareKeyframe(1))
        feed.offer(Self.delta(2))

        let watcher = Watcher(tap.subscribe())
        try await waitUntil("订上了") { tap.viewerCount == 1 }
        feed.offer(Self.delta(3))
        feed.offer(Self.delta(4))
        feed.offer(Self.bareKeyframe(5))
        feed.offer(Self.delta(6))
        try await waitUntil("关键帧和它后面的一帧到了") { watcher.events.count == 2 }
        XCTAssertEqual(
            watcher.events, [.frame(Self.completed(Self.bareKeyframe(5))), .frame(Self.delta(6))],
            "从关键帧起；关键帧前面补上了参数集，增量帧一个字节不动")
        watcher.cancel()
    }

    /// 自己带齐参数集的关键帧原样给；只有参数集的那一条不给（里面没有画面）。
    func testAKeyframeThatCarriesItsOwnParameterSetsIsPassedAsItIs() async throws {
        let tap = PreviewTap()
        let feed = tap.beginStream()
        let watcher = Watcher(tap.subscribe())
        try await waitUntil("订上了") { tap.viewerCount == 1 }
        feed.offer(Self.configuration)
        feed.offer(Self.fullKeyframe(1))
        feed.offer(Self.delta(2))
        try await waitUntil("两帧到了") { watcher.events.count == 2 }
        // 看着的中途又来一条只有参数集的：照样不给。
        feed.offer(Self.configuration)
        feed.offer(Self.delta(3))
        try await waitUntil("第三帧到了") { watcher.events.count == 3 }
        XCTAssertEqual(
            watcher.events, [.frame(Self.fullKeyframe(1)), .frame(Self.delta(2)), .frame(Self.delta(3))])
        watcher.cancel()
    }

    /// 参数集一次都没见过，来了一个不带参数集的关键帧：起不了解码，刚订上的人不收它，接着等。
    func testAKeyframeThatCannotStartADecoderIsNotGivenToAViewerWhoIsWaiting() async throws {
        let tap = PreviewTap()
        let feed = tap.beginStream()
        let watcher = Watcher(tap.subscribe())
        try await waitUntil("订上了") { tap.viewerCount == 1 }
        feed.offer(Self.bareKeyframe(1))
        feed.offer(Self.delta(2))
        feed.offer(Self.fullKeyframe(3))
        try await waitUntil("起得了的那一个到了") { watcher.events.count == 1 }
        XCTAssertEqual(watcher.events, [.frame(Self.fullKeyframe(3))])
        watcher.cancel()
    }

    /// 没人取：最多排 `backlog` 帧（30），排满之后新来的不进，而且到下一个关键帧之前的都不进；交帧的那一头
    /// 从不等。之后来取：先拿到排着的那 30 帧（它们是连着的），再从下一个排得进的关键帧接上。
    func testAViewerThatFallsBehindSkipsToTheNextKeyframeAndTheSourceNeverWaits() async throws {
        let notes = RecordingNotes()
        let tap = PreviewTap(notes: notes)
        let feed = tap.beginStream()
        let room = PreviewTap.backlog
        XCTAssertEqual(room, 30, "每秒 60 幅时是半秒")
        do {
            var iterator = tap.subscribe().makeAsyncIterator()
            feed.offer(Self.fullKeyframe(1))
            for mark in 2...200 { feed.offer(Self.delta(UInt8(mark))) }  // 一口气交 199 帧，没人取：当场都返回了
            feed.offer(Self.fullKeyframe(201))
            feed.offer(Self.delta(202))

            var got: [PreviewEvent] = []
            for _ in 0..<room {
                let event = await iterator.next()
                got.append(try XCTUnwrap(event))
            }
            let expected =
                [PreviewEvent.frame(Self.fullKeyframe(1))] + (2...room).map { .frame(Self.delta(UInt8($0))) }
            XCTAssertEqual(got, expected, "排着的 30 帧是连着的")
            // 排满那一会儿来的（31…200）都没进；201 是关键帧，可那时还排满着，也没进——接着等下一个。
            feed.offer(Self.delta(203))
            feed.offer(Self.fullKeyframe(204))
            feed.offer(Self.delta(205))
            let resumed = await iterator.next()
            XCTAssertEqual(resumed, .frame(Self.fullKeyframe(204)), "从排得进的下一个关键帧接上，中间的增量帧不给")
            let after = await iterator.next()
            XCTAssertEqual(after, .frame(Self.delta(205)))
        }
        // 不取了（流丢掉）：记下这一回给了 32 帧、排满被拦了两回（31 号那一帧、201 号那个关键帧）。
        try await waitUntil("走了") { tap.viewerCount == 0 }
        XCTAssertEqual(lines(notes), ["state=shown viewers=1", "state=hidden frames=32 drops=2 viewers=0"])
    }

    /// 跟不上停住的一位：被丢的那一下记下时刻、往上说一声；它把排着的取完、开始干等的那一下再说一声。
    /// 「现在来一个关键帧接得住的那些，最早什么时候停住的」：排着的还满着（它没在取）不算，取走一帧有了空位
    /// 就算，时刻是被丢的那一刻；关键帧到了就不再停着。
    func testAStalledViewerIsTimedFromTheDropAndReportedAgainWhenItRunsDry() async throws {
        let time = Moment()
        let tap = PreviewTap(now: { time.now })
        let said = Counter()
        tap.whenStalled { said.increment() }
        let feed = tap.beginStream()
        let stream = tap.subscribe()
        var iterator = stream.makeAsyncIterator()
        time.set(seconds: 10)
        feed.offer(Self.fullKeyframe(1))
        for mark in 2...PreviewTap.backlog { feed.offer(Self.delta(UInt8(mark))) }
        XCTAssertEqual(said.value, 0, "正好排满：还没丢")
        XCTAssertNil(tap.earliestStallThatCouldResume)

        time.set(seconds: 20)
        feed.offer(Self.delta(100))
        XCTAssertEqual(said.value, 1, "排不进了：被丢到下一个关键帧，说一声")
        time.set(seconds: 21)
        feed.offer(Self.delta(101))
        feed.offer(Self.fullKeyframe(102))  // 还满着：这个关键帧也进不去
        XCTAssertEqual(said.value, 1, "已经停着：再丢不重复说")
        XCTAssertNil(tap.earliestStallThatCouldResume, "排着的还满着——它没在取，要来关键帧也进不去")

        time.set(seconds: 25)
        let first = await iterator.next()
        XCTAssertEqual(first, .frame(Self.fullKeyframe(1)))
        XCTAssertEqual(
            tap.earliestStallThatCouldResume, Instant(nanos: 20_000_000_000),
            "取走一帧有了空位：现在接得住；停住的时刻是头一回被丢的那一刻，不是后来再丢、开始取的时刻")
        for _ in 2...PreviewTap.backlog { _ = await iterator.next() }
        XCTAssertEqual(said.value, 1, "排着的刚取完，还没开始等")

        // 接着取：没有了，干等——它那头的画面从这一刻起不动了。
        let watcher = Watcher(stream)
        try await waitUntil("干等的那一下又说了一声") { said.value == 2 }
        XCTAssertEqual(tap.earliestStallThatCouldResume, Instant(nanos: 20_000_000_000))
        feed.offer(Self.delta(103))
        XCTAssertEqual(watcher.events, [], "停着的时候增量帧不给")
        XCTAssertNotNil(tap.earliestStallThatCouldResume)

        feed.offer(Self.fullKeyframe(104))
        try await waitUntil("关键帧到了，接上了") { watcher.events == [.frame(Self.fullKeyframe(104))] }
        XCTAssertNil(tap.earliestStallThatCouldResume, "接上了：不再算停着")
        XCTAssertEqual(said.value, 2)
        watcher.cancel()
    }

    /// 上一回停住留下的时刻不带到下一回：接上之后又被丢，时刻是这一回的。几位都停着时给最早的那一个。
    /// 换了码流、清了屏，都不再算停着。
    func testEachStallHasItsOwnTimeAndEndsWithTheStream() async throws {
        let time = Moment()
        let tap = PreviewTap(now: { time.now })
        var feed = tap.beginStream()
        let room = PreviewTap.backlog
        func stalledAt() -> Int64? { tap.earliestStallThatCouldResume.map { $0.nanos / 1_000_000_000 } }

        // 头一位：10 秒时被丢；取完排着的，关键帧来了接上。
        var first = tap.subscribe().makeAsyncIterator()
        time.set(seconds: 10)
        feed.offer(Self.fullKeyframe(1))
        for mark in 0..<room { feed.offer(Self.delta(UInt8(mark))) }
        for _ in 0..<room { _ = await first.next() }
        XCTAssertEqual(stalledAt(), 10)
        feed.offer(Self.fullKeyframe(2))
        XCTAssertNil(stalledAt(), "接上了")

        // 40 秒时又被丢（排着的还满着，先不取）。
        time.set(seconds: 40)
        for mark in 0..<room { feed.offer(Self.delta(UInt8(mark))) }
        XCTAssertNil(stalledAt(), "排着的满着：先不算")

        // 第二位 50 秒时订上、拿到关键帧（头一位满着，这个关键帧进不去），接着也被丢。
        var second = tap.subscribe().makeAsyncIterator()
        time.set(seconds: 50)
        feed.offer(Self.fullKeyframe(3))
        for mark in 0..<room { feed.offer(Self.delta(UInt8(mark))) }
        _ = await second.next()
        XCTAssertEqual(stalledAt(), 50, "只有第二位接得住")
        _ = await first.next()
        XCTAssertEqual(stalledAt(), 40, "头一位也有空位了：给最早的；是这一回的 40，不是上一回的 10")

        // 换了码流：都不算了（新码流的头一帧就是关键帧）。
        feed = tap.beginStream()
        XCTAssertNil(stalledAt(), "换了码流")

        // 再停住一回，清屏：也不算。
        var third = tap.subscribe().makeAsyncIterator()
        time.set(seconds: 60)
        feed.offer(Self.fullKeyframe(4))
        for mark in 0..<room { feed.offer(Self.delta(UInt8(mark))) }
        _ = await third.next()
        XCTAssertEqual(stalledAt(), 60)
        tap.clear()
        XCTAssertNil(stalledAt(), "清了屏")
    }

    /// 显示那一头自己说丢了帧（它一直在取，这里看不出它停着）：收着码流、有人订着时才算数，记下时刻、往上
    /// 说一声；已经记着一回的再说不重复记、时刻不往后挪。起得了解码的关键帧给出去了、换了码流、清了屏、
    /// 订的人都走了，这一回就到此为止；增量帧、起不了解码的关键帧不算。
    func testTheDisplaySideCanSayItFellBehind() async throws {
        let time = Moment()
        let tap = PreviewTap(now: { time.now })
        let said = Counter()
        tap.whenStalled { said.increment() }
        func stalledAt() -> Int64? { tap.earliestStallThatCouldResume.map { $0.nanos / 1_000_000_000 } }

        tap.viewerFellBehind()
        XCTAssertNil(stalledAt(), "还没开始收码流：不算数")
        var feed = tap.beginStream()
        tap.viewerFellBehind()
        XCTAssertNil(stalledAt(), "没有人订着：不算数")
        XCTAssertEqual(said.value, 0)

        let watcher = Watcher(tap.subscribe())
        try await waitUntil("订上了") { tap.viewerCount == 1 }
        feed.offer(Self.bareKeyframe(1))  // 参数集还没见过：这个关键帧起不了解码
        time.set(seconds: 10)
        tap.viewerFellBehind()
        XCTAssertEqual(stalledAt(), 10)
        XCTAssertEqual(said.value, 1)
        time.set(seconds: 12)
        tap.viewerFellBehind()
        XCTAssertEqual(stalledAt(), 10, "已经记着一回：时刻不往后挪")
        XCTAssertEqual(said.value, 1, "也不重复说")

        feed.offer(Self.bareKeyframe(2))
        XCTAssertEqual(stalledAt(), 10, "起不了解码的关键帧没给出去：不算")
        feed.offer(Self.fullKeyframe(3))
        feed.offer(Self.delta(4))
        try await waitUntil("关键帧和后面一帧到了") { watcher.events.count == 2 }
        XCTAssertNil(stalledAt(), "起得了解码的关键帧给出去了：这一回到此为止")

        time.set(seconds: 20)
        tap.viewerFellBehind()
        feed.offer(Self.delta(5))
        XCTAssertEqual(stalledAt(), 20, "增量帧不算")
        feed = tap.beginStream()
        XCTAssertNil(stalledAt(), "换了码流")

        feed.offer(Self.fullKeyframe(6))
        tap.viewerFellBehind()
        XCTAssertEqual(stalledAt(), 20)
        tap.clear()
        XCTAssertNil(stalledAt(), "清了屏")
        tap.viewerFellBehind()
        XCTAssertNil(stalledAt(), "清屏之后、下一条码流之前：不算数")

        feed = tap.beginStream()
        time.set(seconds: 30)
        tap.viewerFellBehind()
        XCTAssertEqual(stalledAt(), 30)
        watcher.cancel()
        try await waitUntil("订的人走了") { tap.viewerCount == 0 }
        XCTAssertNil(stalledAt(), "没有人订着了")
        XCTAssertEqual(said.value, 4)
    }

    /// 没设 `whenStalled`：跟不上照样丢、照样记时刻，只是没人听。
    func testWithoutAStallHandlerNothingIsCalled() async throws {
        let tap = PreviewTap()
        let feed = tap.beginStream()
        let stream = tap.subscribe()
        feed.offer(Self.fullKeyframe(1))
        for mark in 0...PreviewTap.backlog { feed.offer(Self.delta(UInt8(mark))) }
        var iterator = stream.makeAsyncIterator()
        _ = await iterator.next()
        XCTAssertNotNil(tap.earliestStallThatCouldResume)
        tap.viewerFellBehind()
    }

    /// 一次投屏结束：排着的画面扔掉，收到一次「清屏」（接连清两次只说一次）；下一次投屏（另一条码流）又从
    /// 关键帧起，而且上一次投屏记着的参数集不带过来。
    func testClearingDropsWhatIsQueuedSaysSoOnceAndStartsOverFromAKeyframe() async throws {
        let tap = PreviewTap()
        var feed = tap.beginStream()
        var iterator = tap.subscribe().makeAsyncIterator()
        feed.offer(Self.configuration)
        feed.offer(Self.bareKeyframe(1))
        feed.offer(Self.delta(2))
        tap.clear()
        tap.clear()
        feed = tap.beginStream()
        feed.offer(Self.delta(3))
        feed.offer(Self.bareKeyframe(4))  // 参数集是上一次投屏的，不作数：这个关键帧起不了解码
        feed.offer(Self.configuration)
        feed.offer(Self.bareKeyframe(5))  // 这一个进了队
        tap.clear()  // 又清：5 号也扔掉。没取走的「清屏」不攒，排着的还是一个

        let first = await iterator.next()
        XCTAssertEqual(first, .cleared, "排着的画面都没了，只有一个清屏")
        feed = tap.beginStream()
        feed.offer(Self.delta(6))
        feed.offer(Self.fullKeyframe(7))
        let second = await iterator.next()
        XCTAssertEqual(second, .frame(Self.fullKeyframe(7)), "清屏之后又从关键帧起")

        // 给过画面之后再清：要再说一次。
        tap.clear()
        let third = await iterator.next()
        XCTAssertEqual(third, .cleared)
    }

    /// 正等着取的时候清屏：等着的那一下拿到的就是「清屏」；紧接着再清一次不再说（它那头已经是空的）。
    func testAViewerWaitingForAFrameIsToldOnceWhenThePictureIsCleared() async throws {
        let tap = PreviewTap()
        var feed = tap.beginStream()
        let watcher = Watcher(tap.subscribe())
        try await waitUntil("订上了") { tap.viewerCount == 1 }
        feed.offer(Self.fullKeyframe(1))
        try await waitUntil("一帧到了") { watcher.events.count == 1 }
        tap.clear()
        try await waitUntil("清屏到了") { watcher.events.count == 2 }
        tap.clear()
        feed = tap.beginStream()
        feed.offer(Self.fullKeyframe(2))
        try await waitUntil("下一个关键帧到了") { watcher.events.count == 3 }
        XCTAssertEqual(
            watcher.events, [.frame(Self.fullKeyframe(1)), .cleared, .frame(Self.fullKeyframe(2))],
            "第二次清屏没有再说一遍")
        watcher.cancel()
    }

    /// 还没给过画面的人：清屏不用告诉他（他那头本来就是空的）。
    func testAViewerThatHasSeenNothingIsNotToldToClear() async throws {
        let tap = PreviewTap()
        var feed = tap.beginStream()
        var iterator = tap.subscribe().makeAsyncIterator()
        tap.clear()
        feed = tap.beginStream()
        feed.offer(Self.fullKeyframe(1))
        let first = await iterator.next()
        XCTAssertEqual(first, .frame(Self.fullKeyframe(1)))
    }

    /// 清屏之后，上一次投屏记着的参数集不作数：不带参数集的关键帧起不了解码，要等这一次自己的参数集。
    func testParameterSetsFromBeforeAClearAreNotUsedAfterIt() async throws {
        let tap = PreviewTap()
        var feed = tap.beginStream()
        var iterator = tap.subscribe().makeAsyncIterator()
        feed.offer(Self.configuration)
        feed.offer(Self.bareKeyframe(1))
        tap.clear()
        feed = tap.beginStream()
        feed.offer(Self.bareKeyframe(2))  // 参数集是清屏之前的：不拿来补
        feed.offer(Self.fullKeyframe(3))
        var got: [PreviewEvent] = []
        for _ in 0..<2 {
            let event = await iterator.next()
            got.append(try XCTUnwrap(event))
        }
        XCTAssertEqual(got, [.cleared, .frame(Self.fullKeyframe(3))], "1 号排着时被清掉了；2 号没给")
    }

    /// 内容源重新起一条码流（为换画面尺寸重新开始的那一趟）：不清屏；上一条码流排着的照常给完，新码流从它的
    /// 关键帧起，参数集也要它自己的。
    func testANewStreamStartsFromItsOwnKeyframeWithoutClearingThePicture() async throws {
        let tap = PreviewTap()
        var feed = tap.beginStream()
        var iterator = tap.subscribe().makeAsyncIterator()
        feed.offer(Self.configuration)
        feed.offer(Self.bareKeyframe(1))
        feed.offer(Self.delta(2))
        feed = tap.beginStream()
        feed.offer(Self.delta(3))  // 新码流在它的关键帧之前的：不给
        feed.offer(Self.bareKeyframe(4))  // 参数集是上一条码流的：不拿来补
        feed.offer(Self.configuration)
        feed.offer(Self.bareKeyframe(5))
        feed.offer(Self.delta(6))
        var got: [PreviewEvent] = []
        for _ in 0..<4 {
            let event = await iterator.next()
            got.append(try XCTUnwrap(event))
        }
        XCTAssertEqual(
            got,
            [
                .frame(Self.completed(Self.bareKeyframe(1))), .frame(Self.delta(2)),
                .frame(Self.completed(Self.bareKeyframe(5))), .frame(Self.delta(6)),
            ], "没有清屏；旧码流排着的两帧给完，新码流从 5 号关键帧起")
    }

    /// 一次投屏结束、清了屏之后，那个内容源收尾时还吐出来的帧不收：清掉的画面不被它
    /// 画回来，码流不算「又出过画面」，它的参数集也不记——下一次投屏的码流要自己的。下一次开始之后旧口子
    /// 再交也一样。
    func testFramesTheOldSourceStillHandsOverAfterTheCastEndedAreRefused() async throws {
        let tap = PreviewTap()
        let old = tap.beginStream()
        let watcher = Watcher(tap.subscribe())
        try await waitUntil("订上了") { tap.viewerCount == 1 }
        old.offer(Self.configuration)
        old.offer(Self.bareKeyframe(1))
        try await waitUntil("一帧到了") { watcher.events.count == 1 }
        tap.clear()
        try await waitUntil("清屏到了") { watcher.events.count == 2 }

        // 内容源还在收尾：又吐了一份参数集、一个自己带齐参数集的关键帧、一帧增量。
        old.offer(Self.configuration)
        old.offer(Self.fullKeyframe(2))
        old.offer(Self.delta(3))
        let seen = Flags()
        let late = tap.subscribe { seen.add($0) }
        XCTAssertEqual(seen.list, [false], "码流没有「又出过画面」：这时订上的不算半路来的")
        XCTAssertFalse(tap.hasViewerWaitingForARequestedKeyframe)

        // 下一次投屏：旧口子还在交的照样不要；收尾时交来的那份参数集没被记下，不带参数集的关键帧起不了解码。
        let next = tap.beginStream()
        old.offer(Self.configuration)
        old.offer(Self.fullKeyframe(4))
        next.offer(Self.bareKeyframe(5))
        next.offer(Self.fullKeyframe(6))
        try await waitUntil("新的一次的关键帧到了") { watcher.events.count == 3 }
        XCTAssertEqual(
            watcher.events,
            [.frame(Self.completed(Self.bareKeyframe(1))), .cleared, .frame(Self.fullKeyframe(6))],
            "清屏之后到新的一次的关键帧之间，什么都没有再画上去")
        watcher.cancel()
        _ = late
    }

    /// 换了码流（为换画面尺寸重新开始的那一趟）之后，上一条码流的内容源收尾时还吐出来的帧不收：不混进新
    /// 码流里，它的参数集也不拿来补新码流的关键帧。
    func testFramesFromTheStreamBeforeAreRefusedOnceANewStreamBegan() async throws {
        let tap = PreviewTap()
        let old = tap.beginStream()
        var iterator = tap.subscribe().makeAsyncIterator()
        old.offer(Self.fullKeyframe(1))
        let new = tap.beginStream()
        old.offer(Self.configuration)
        old.offer(Self.fullKeyframe(2))
        old.offer(Self.delta(3))
        let seen = Flags()
        let late = tap.subscribe { seen.add($0) }
        XCTAssertEqual(seen.list, [false], "新码流还没出过画面：旧码流的尾帧不算")
        new.offer(Self.bareKeyframe(4))  // 新码流自己的参数集还没来；旧口子刚交的那一份不作数
        new.offer(Self.fullKeyframe(5))
        old.offer(Self.delta(6))
        new.offer(Self.delta(7))
        var got: [PreviewEvent] = []
        for _ in 0..<3 {
            let event = await iterator.next()
            got.append(try XCTUnwrap(event))
        }
        XCTAssertEqual(
            got, [.frame(Self.fullKeyframe(1)), .frame(Self.fullKeyframe(5)), .frame(Self.delta(7))],
            "旧码流排着的照常给完；之后只有新码流的，从它起得了解码的关键帧起")
        _ = late
    }

    /// 接在内容源上的样子（`MeteredSource`）：内容源交出的每一帧画面经它进这条码流的口子；清了屏之后同一个
    /// 内容源再交出来的，接收端那一路照常拿到，预览不收。
    func testAMeteredSourceFeedsThePreviewOnlyWhileItsStreamIsTheCurrentOne() async throws {
        let tap = PreviewTap()
        let frames = [Self.fullKeyframe(1), Self.delta(2), Self.fullKeyframe(3), Self.delta(4)]
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: InMemoryFabric())
        let metered = MeteredSource(
            ListedSource(frames), probe: ThroughputProbe(clock: env.clock), preview: tap.beginStream())
        let format = NegotiatedFormat(width: 1280, height: 720, fps: 60, videoCodec: .h264, hasAudio: false)
        var out = try await metered.start(prefer: format, env: env).makeAsyncIterator()
        let watcher = Watcher(tap.subscribe())
        try await waitUntil("订上了") { tap.viewerCount == 1 }

        // 取一帧，内容源那一头就交一帧：它返回时这一帧已经进过口子了。
        var passed: [MediaFrame] = []
        for _ in 0..<2 {
            let frame = await out.next()
            passed.append(try XCTUnwrap(frame))
        }
        try await waitUntil("头两帧到了预览") { watcher.events.count == 2 }
        tap.clear()
        try await waitUntil("清屏到了") { watcher.events.count == 3 }
        for _ in 0..<2 {
            let frame = await out.next()
            passed.append(try XCTUnwrap(frame))
        }
        let ended = await out.next()
        XCTAssertNil(ended)

        XCTAssertEqual(passed, frames.map(MediaFrame.video), "接收端那一路四帧都照常拿到")
        // 再订一位：清屏之后那两帧（其中一个是带齐参数集的关键帧）要是进了口子，码流就算出过画面了。
        let seen = Flags()
        let late = tap.subscribe { seen.add($0) }
        XCTAssertEqual(seen.list, [false])
        XCTAssertEqual(
            watcher.events, [.frame(Self.fullKeyframe(1)), .frame(Self.delta(2)), .cleared],
            "清屏之后内容源又交的两帧没有画回预览")
        watcher.cancel()
        _ = late
    }

    /// 不订了——取它的任务被取消，或者流被丢弃——这一位就走了：流结束，之后的帧不再为它留，记一笔。
    func testAViewerLeavesWhenItsTaskIsCancelledOrItsStreamIsDropped() async throws {
        let notes = RecordingNotes()
        let tap = PreviewTap(notes: notes)
        let feed = tap.beginStream()
        let watcher = Watcher(tap.subscribe())
        try await waitUntil("订上了") { tap.viewerCount == 1 }
        feed.offer(Self.fullKeyframe(1))
        feed.offer(Self.delta(2))
        try await waitUntil("两帧到了") { watcher.events.count == 2 }
        watcher.cancel()
        try await waitUntil("走了") { tap.viewerCount == 0 && watcher.isFinished }
        feed.offer(Self.delta(3))
        XCTAssertEqual(watcher.events.count, 2)

        // 流拿到手没有取、直接丢掉：也算走了。
        do {
            let unused = tap.subscribe()
            XCTAssertEqual(tap.viewerCount, 1)
            feed.offer(Self.fullKeyframe(4))
            _ = unused
        }
        try await waitUntil("丢掉的那一条也走了") { tap.viewerCount == 0 }
        XCTAssertEqual(
            lines(notes),
            [
                "state=shown viewers=1", "state=hidden frames=2 drops=0 viewers=0",
                "state=shown viewers=1", "state=hidden frames=1 drops=0 viewers=0",
            ])
    }

    /// 订上时叫一次 `onAppear`，带着「订上的这一刻码流出没出过画面」：只有参数集的不算出过；出过之后订上的
    /// 才算半路来的；换了码流、清了屏又从没出过算起。
    func testOnAppearSaysWhetherTheStreamHasAlreadyShownAPicture() {
        let tap = PreviewTap()
        var feed = tap.beginStream()
        let seen = Flags()
        var kept: [AsyncStream<PreviewEvent>] = []
        kept.append(tap.subscribe { seen.add($0) })
        feed.offer(Self.configuration)
        kept.append(tap.subscribe { seen.add($0) })
        feed.offer(Self.fullKeyframe(1))
        kept.append(tap.subscribe { seen.add($0) })
        feed = tap.beginStream()
        kept.append(tap.subscribe { seen.add($0) })
        feed.offer(Self.delta(2))  // 没人收它，可它是画面：码流出过画面了
        kept.append(tap.subscribe { seen.add($0) })
        tap.clear()
        kept.append(tap.subscribe { seen.add($0) })
        XCTAssertEqual(seen.list, [false, false, true, false, true, false])
        XCTAssertEqual(tap.viewerCount, kept.count)
    }

    /// 「有没有人是半路订上的、还没等到关键帧」：订上时码流还没出过画面的不算；半路订上的算，等到关键帧就
    /// 不算了；自己跟不上被丢到下一个关键帧的不算；换了码流、清了屏都不算（新码流的头一帧就是关键帧）。
    func testWhoIsStillWaitingForARequestedKeyframe() async throws {
        let tap = PreviewTap()
        var feed = tap.beginStream()
        XCTAssertFalse(tap.hasViewerWaitingForARequestedKeyframe)
        var early = tap.subscribe().makeAsyncIterator()
        XCTAssertFalse(tap.hasViewerWaitingForARequestedKeyframe, "订上时还没出过画面：头一帧就是关键帧")
        feed.offer(Self.fullKeyframe(1))
        XCTAssertFalse(tap.hasViewerWaitingForARequestedKeyframe)

        var late = tap.subscribe().makeAsyncIterator()
        XCTAssertTrue(tap.hasViewerWaitingForARequestedKeyframe, "半路订上的：要等关键帧")
        feed.offer(Self.delta(2))
        XCTAssertTrue(tap.hasViewerWaitingForARequestedKeyframe, "增量帧不解决问题")
        feed.offer(Self.fullKeyframe(3))
        XCTAssertFalse(tap.hasViewerWaitingForARequestedKeyframe, "关键帧到了")
        let lateFirst = await late.next()
        XCTAssertEqual(lateFirst, .frame(Self.fullKeyframe(3)))

        // 先订上的那位一直不取，排满了被丢到下一个关键帧：那是它自己跟不上，不算。
        for mark in 4...(PreviewTap.backlog + 8) { feed.offer(Self.delta(UInt8(mark))) }
        XCTAssertFalse(tap.hasViewerWaitingForARequestedKeyframe)
        XCTAssertNil(tap.earliestStallThatCouldResume, "它排着的还满着")
        let earlyFirst = await early.next()
        XCTAssertEqual(earlyFirst, .frame(Self.fullKeyframe(1)))

        // 又来一位半路的，没等到关键帧码流就换了 / 屏就清了：不用替它要了。
        var third = tap.subscribe().makeAsyncIterator()
        XCTAssertTrue(tap.hasViewerWaitingForARequestedKeyframe)
        feed = tap.beginStream()
        XCTAssertFalse(tap.hasViewerWaitingForARequestedKeyframe)
        feed.offer(Self.fullKeyframe(20))
        let fourth = tap.subscribe()
        XCTAssertTrue(tap.hasViewerWaitingForARequestedKeyframe)
        tap.clear()
        XCTAssertFalse(tap.hasViewerWaitingForARequestedKeyframe)
        // 第三位看过新码流的那个关键帧，清屏时收到一次「清屏」；第四位那头本来就是空的，什么都不给它
        // （所以这里不去等它——等不来）。
        let thirdSaw = await third.next()
        XCTAssertEqual(thirdSaw, .cleared)
        XCTAssertEqual(tap.viewerCount, 4)
        _ = fourth
    }

    /// 可以同时有几位，各排各的：一位跟不上不连累另一位。订上时叫一次 `onAppear`。
    func testViewersAreIndependentAndEachSubscriptionCallsOnAppearOnce() async throws {
        let tap = PreviewTap()
        let feed = tap.beginStream()
        let appeared = Counter()
        let quick = Watcher(tap.subscribe { _ in appeared.increment() })
        var slow = tap.subscribe { _ in appeared.increment() }.makeAsyncIterator()
        XCTAssertEqual(appeared.value, 2)
        try await waitUntil("都订上了") { tap.viewerCount == 2 }
        // 一帧一帧交，每一帧等一直取着的那位拿到再交下一帧（交得比它取得快，它也会排满）。
        let room = PreviewTap.backlog
        for mark in 1...(room + 5) {
            feed.offer(mark == 1 ? Self.fullKeyframe(1) : Self.delta(UInt8(mark)))
            try await waitUntil("一直取着的那位拿到第 \(mark) 帧") { quick.events.count == mark }
        }
        var got: [PreviewEvent] = []
        for _ in 0..<room {
            let event = await slow.next()
            got.append(try XCTUnwrap(event))
        }
        XCTAssertEqual(got.last, .frame(Self.delta(UInt8(room))), "不取的那位只排着头 30 帧")
        XCTAssertEqual(quick.events.count, room + 5, "一直取着的那位一帧不少")
        quick.cancel()
    }

    /// 开头那几个参数集怎么认：前面、中间夹着别的小单元（分隔符、附加信息）照样认得出；H.265 的三样也认；
    /// 平常的一帧（开头就是片）没有参数集；只有参数集的没有画面；读不出起始码的当有画面。
    func testTheLeadingParameterSetsOfAUnit() {
        let aud = Data([0x09, 0xF0])
        let sei = Data([0x06, 0x05, 0x01, 0x80])
        func lead(_ data: Data, _ codec: VideoCodec = .h264) -> ([Data], Bool) {
            let found = PreviewTap.lead(of: data, codec: codec)
            return (found.parameterSets, found.hasPicture)
        }
        var found = lead(Self.unit(aud, Self.sps, sei, Self.pps, Self.idr(1)))
        XCTAssertEqual(found.0, [Self.sps, Self.pps])
        XCTAssertTrue(found.1)
        found = lead(Self.unit(Self.slice(1)))
        XCTAssertEqual(found.0, [])
        XCTAssertTrue(found.1)
        found = lead(Self.unit(Self.sps, Self.pps))
        XCTAssertEqual(found.0, [Self.sps, Self.pps])
        XCTAssertFalse(found.1, "只有参数集：没有画面")
        // 三字节的起始码、参数集后面紧跟着四字节起始码（前面那个 0 不算进参数集里）。
        found = lead(Data([0, 0, 1]) + Self.sps + Self.code + Self.pps + Data([0, 0, 1]) + Self.idr(1))
        XCTAssertEqual(found.0, [Self.sps, Self.pps])
        XCTAssertTrue(found.1)
        // H.265：VPS(32) / SPS(33) / PPS(34)，随机接入点（19）。
        let vps = Data([0x40, 0x01, 0x0C])
        let sps265 = Data([0x42, 0x01, 0x01])
        let pps265 = Data([0x44, 0x01, 0xC1])
        let irap = Data([0x26, 0x01, 0xAF])
        found = lead(Self.unit(vps, sps265, pps265, irap), .h265)
        XCTAssertEqual(found.0, [vps, sps265, pps265])
        XCTAssertTrue(found.1)
        found = lead(Data([1, 2, 3]))
        XCTAssertEqual(found.0, [])
        XCTAssertTrue(found.1, "读不出起始码：当它有画面，不拦")
        found = lead(Data())
        XCTAssertFalse(found.1)
    }

    /// H.265 的关键帧同样补齐：三样参数集都要有。
    func testAnHEVCKeyframeIsCompletedWithAllThreeParameterSets() async throws {
        let vps = Data([0x40, 0x01, 0x0C])
        let sps = Data([0x42, 0x01, 0x01])
        let pps = Data([0x44, 0x01, 0xC1])
        let irap = Data([0x26, 0x01, 0xAF])
        let tap = PreviewTap()
        let feed = tap.beginStream()
        var iterator = tap.subscribe().makeAsyncIterator()
        // 只见过两样：不够起解码。
        feed.offer(VideoFrame(codec: .h265, annexB: Self.unit(vps, sps), ptsNanos: 0, keyframe: false))
        feed.offer(VideoFrame(codec: .h265, annexB: Self.unit(irap), ptsNanos: 1, keyframe: true))
        feed.offer(VideoFrame(codec: .h265, annexB: Self.unit(pps), ptsNanos: 2, keyframe: false))
        feed.offer(VideoFrame(codec: .h265, annexB: Self.unit(irap), ptsNanos: 3, keyframe: true))
        let first = await iterator.next()
        XCTAssertEqual(
            first,
            .frame(
                VideoFrame(codec: .h265, annexB: Self.unit(vps, sps, pps, irap), ptsNanos: 3, keyframe: true))
        )
    }
}

/// 按顺序交出给定的那几帧画面、然后结束的内容源。
private struct ListedSource: ProjectionSource {
    let id = SourceID("listed")
    let capabilities = SourceCapabilities(
        codecs: [.h264], maxWidth: 1920, maxHeight: 1080, maxFPS: 60, providesAudio: false)
    let frames: [VideoFrame]

    init(_ frames: [VideoFrame]) { self.frames = frames }

    func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
        let frames = self.frames
        return AsyncStream { continuation in
            for frame in frames { continuation.yield(.video(frame)) }
            continuation.finish()
        }
    }

    func inject(_ event: InputEvent) async {}
    func stop() async {}
}

/// 记下回调带来的那几个真假。
private final class Flags: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Bool] = []
    func add(_ value: Bool) { lock.withLock { values.append(value) } }
    var list: [Bool] { lock.withLock { values } }
}

/// 用例拨的「现在几点」。
private final class Moment: @unchecked Sendable {
    private let lock = NSLock()
    private var nanos: Int64 = 0
    var now: Instant { lock.withLock { Instant(nanos: nanos) } }
    func set(seconds: Int64) { lock.withLock { nanos = seconds * 1_000_000_000 } }
}

/// 数回调被叫了几次。
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}
