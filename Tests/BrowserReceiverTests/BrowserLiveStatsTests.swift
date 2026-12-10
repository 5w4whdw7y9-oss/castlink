import CastLinkCore
import CastLinkPorts
import Foundation
import XCTest

@testable import BrowserReceiver

/// 给人看的实时数里车机浏览器这一头（`BrowserMultiViewerSession.liveStats`）：交给网络去发了
/// 多少幅画面、我们自己没给多少幅、清过几次队、此刻积了多少、几位在看。
///
/// 这一种接收端可以有好几位观众，三个累计数是各位合起来的；观众走了不往回跳；会话收尾之后还读得出。
/// 这些数只给人看，不参与任何判断——所以这里钉的是「数得对不对」。
final class BrowserLiveStatsTests: XCTestCase {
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

    private struct Rig: Sendable {
        let listener = Listener()
        let clock = ManualMicroClock()
        let inputs = RecordedInputs()
        let session: BrowserMultiViewerSession

        init() {
            let clock = clock
            session = BrowserMultiViewerSession(
                listener: listener, format: .hd1080p30, nowMicros: { clock.now })
            session.start()
            let (session, inputs) = (session, inputs)
            Task {
                for await event in session.inputEvents { inputs.record(event) }
                inputs.markFinished()
            }
        }

        /// 接入一位观众并走到「准备好了」（它的 ping 有了回音：同一位观众的消息按先后处理）。
        func join(decoder: String = "webcodecs", file: StaticString = #filePath, line: UInt = #line)
            async throws -> GatedBrowserChannel
        {
            let channel = GatedBrowserChannel()
            let before = session.viewerCount
            listener.connect(channel)
            let session = session
            try await eventually("观众接入", file: file, line: line) { session.viewerCount == before + 1 }
            let page = TestPageNumbers.shared.next()
            channel.push(#"{"type":"ready","decoder":"\#(decoder)","viewer":"\#(page)","h265":true}"#)
            channel.push(#"{"type":"ping","t0":1}"#)
            try await eventually("观众就绪", file: file, line: line) {
                channel.deliveredTexts(ofType: "pong").count == 1
            }
            return channel
        }

        func send(_ frames: MediaFrame...) async throws {
            for frame in frames { try await session.send(frame) }
        }

        /// 等这位观众收到的画面正好这么多条。
        func settle(
            _ channel: GatedBrowserChannel, videos: Int, file: StaticString = #filePath, line: UInt = #line
        ) async throws {
            try await eventually(
                "这位观众收到 \(videos) 条画面（此刻 \(channel.deliveredVideoKinds.count) 条）", file: file, line: line
            ) { channel.deliveredVideoKinds.count >= videos }
        }

        var stats: SinkLiveStats? { session.liveStats }
    }

    private static let audio = MediaFrame.audio(
        AudioFrame(
            encoding: .pcm, payload: Data(repeating: 1, count: 64), ptsNanos: 0, sampleRate: 48000,
            channels: 2))

    /// 一位观众都没有：画面照来，一幅都没发出去；积了多少说不出（不拿 0 充），观众是 0 位。
    func testWithNobodyWatchingNothingIsSentAndTheBacklogIsUnknown() async throws {
        let rig = Rig()
        try await rig.send(ReviewFrames.key(), ReviewFrames.delta())
        XCTAssertEqual(rig.stats, SinkLiveStats(backlog: nil, backlogClearsAt: .bytes(1 << 20), viewers: 0))
        await rig.session.teardown()
    }

    /// 一位观众、收得动：交给网络几幅就是几幅；声音不算；没丢、没清队，发空了积压是 0 字节。
    func testOneViewerCountsThePicturesHandedToTheNetwork() async throws {
        let rig = Rig()
        let viewer = try await rig.join()
        try await rig.send(
            ReviewFrames.key(), ReviewFrames.delta(), Self.audio, ReviewFrames.delta(), ReviewFrames.delta(),
            Self.audio, ReviewFrames.delta())
        try await rig.settle(viewer, videos: 5)
        try await eventually("发空了") { rig.stats?.backlog == .bytes(0) }
        XCTAssertEqual(
            rig.stats,
            SinkLiveStats(
                videoFramesSent: 5, videoFramesDropped: 0, queueClears: 0, backlog: .bytes(0),
                backlogClearsAt: .bytes(1 << 20), viewers: 1))
        await rig.session.teardown()
    }

    /// 它还没等到关键帧时跳过去的增量帧不是「丢」：不算发了，也不算没给。
    func testDeltasSkippedWhileWaitingForAKeyframeAreNeitherSentNorDropped() async throws {
        let rig = Rig()
        let viewer = try await rig.join()
        try await rig.send(
            ReviewFrames.delta(), ReviewFrames.delta(), ReviewFrames.key(), ReviewFrames.delta())
        try await rig.settle(viewer, videos: 2)
        try await eventually("发空了") { rig.stats?.backlog == .bytes(0) }
        XCTAssertEqual(rig.stats?.videoFramesSent, 2)
        XCTAssertEqual(rig.stats?.videoFramesDropped, 0)
        await rig.session.teardown()
    }

    /// 观众收不动（对面不读）：先看得到积压在涨；积过了那道门，排着的整队清掉算一次清队，清掉的和之后
    /// 没给它的每一幅都算「丢」；已经交给网络的那一幅还算发了。它缓过来之后从关键帧重新接上，接着数；
    /// 缓过来了、关键帧还没到的那一段里没给它的也算「丢」（它为了等一个不连累别人的关键帧，可能要停好几秒）。
    func testAStuckViewerShowsTheBacklogThenOneClearAndEveryPictureNotGiven() async throws {
        let rig = Rig()
        let viewer = try await rig.join()
        viewer.block()
        let big = 200_000
        // 头一幅被发送任务取走、卡在网络上（算交给网络了）；之后的排在队里。
        try await rig.send(ReviewFrames.key(big))
        try await eventually("头一幅卡在网络上") { viewer.parkedSends == 1 }
        let first = try XCTUnwrap(rig.stats)
        XCTAssertEqual(first.videoFramesSent, 1)
        guard case .bytes(let inFlight)? = first.backlog else { return XCTFail("此刻积着的应当说得出字节数") }
        XCTAssertGreaterThan(inFlight, big)

        // 再来五幅：都还放得进队列（没过 1 MiB），积压跟着涨，一幅没丢。
        for _ in 0..<5 { try await rig.send(ReviewFrames.delta(big)) }
        let queued = try XCTUnwrap(rig.stats)
        XCTAssertEqual(queued.videoFramesSent, 1, "排着的不算交给网络了")
        XCTAssertEqual(queued.videoFramesDropped, 0)
        XCTAssertEqual(queued.queueClears, 0)
        guard case .bytes(let piled)? = queued.backlog else { return XCTFail("此刻积着的应当说得出字节数") }
        XCTAssertGreaterThan(piled, ViewerCongestionGate.highWater)

        // 第七幅来的时候积压已经过了那道门：这一幅不给，排着的五幅清掉——清队一次，丢六幅。
        try await rig.send(ReviewFrames.delta(big))
        // 之后的两幅画面也不给它；声音不算进「丢了几幅」。
        try await rig.send(ReviewFrames.delta(big), Self.audio, ReviewFrames.delta(big))
        XCTAssertEqual(
            rig.stats,
            SinkLiveStats(
                videoFramesSent: 1, videoFramesDropped: 8, queueClears: 1, backlog: .bytes(inFlight),
                backlogClearsAt: .bytes(1 << 20), viewers: 1))

        // 它缓过来了：卡着的那一幅发完；之后先来的增量帧接不上（等关键帧，这一幅也算没给它），关键帧起接着数。
        viewer.unblock()
        try await eventually("卡着的那一幅发完了") { rig.stats?.backlog == .bytes(0) }
        try await rig.send(ReviewFrames.delta(), ReviewFrames.key(), ReviewFrames.delta())
        try await rig.settle(viewer, videos: 3)
        try await eventually("发空了") { rig.stats?.backlog == .bytes(0) }
        XCTAssertEqual(
            rig.stats,
            SinkLiveStats(
                videoFramesSent: 3, videoFramesDropped: 9, queueClears: 1, backlog: .bytes(0),
                backlogClearsAt: .bytes(1 << 20), viewers: 1))
        await rig.session.teardown()
    }

    /// 清队的时候排着的声音跟着一起清掉，但不算「丢了的画面」：实时数里的「丢」数的是画面幅数
    /// （改坏检查里「清掉的声音也算」那一处原来没有用例抓得住）。
    func testSoundClearedAlongWithTheQueueIsNotCountedAsAPictureNotGiven() async throws {
        let rig = Rig()
        let viewer = try await rig.join()
        viewer.block()
        let big = 200_000
        try await rig.send(ReviewFrames.key(big))
        try await eventually("头一幅卡在网络上") { viewer.parkedSends == 1 }
        // 排进去五幅画面，中间夹着三包声音：都还没过那道门（1 MiB），一幅没丢。
        try await rig.send(ReviewFrames.delta(big), Self.audio, Self.audio, ReviewFrames.delta(big))
        try await rig.send(Self.audio, ReviewFrames.delta(big), ReviewFrames.delta(big))
        try await rig.send(ReviewFrames.delta(big))
        XCTAssertEqual(rig.stats?.videoFramesDropped, 0)
        XCTAssertEqual(rig.stats?.queueClears, 0)

        // 再来一幅：积压过了门，这一幅不给，排着的五幅画面和三包声音清掉——丢的是六幅，声音不在里面。
        try await rig.send(ReviewFrames.delta(big))
        let stats = try XCTUnwrap(rig.stats)
        XCTAssertEqual(stats.queueClears, 1)
        XCTAssertEqual(stats.videoFramesDropped, 6, "清掉的三包声音不算丢了的画面")
        XCTAssertEqual(stats.videoFramesSent, 1)
        viewer.unblock()
        await rig.session.teardown()
    }

    /// 两位观众各算各的、加在一起：同一幅两位都收到算两幅；一位走了，它名下的留着，不往回跳。
    func testViewersAddUpAndAViewerLeavingKeepsItsTotals() async throws {
        let rig = Rig()
        let first = try await rig.join()
        let second = try await rig.join()
        try await rig.send(ReviewFrames.key(), ReviewFrames.delta(), ReviewFrames.delta())
        try await rig.settle(first, videos: 3)
        try await rig.settle(second, videos: 3)
        try await eventually("都发空了") { rig.stats?.backlog == .bytes(0) }
        XCTAssertEqual(rig.stats?.videoFramesSent, 6)
        XCTAssertEqual(rig.stats?.viewers, 2)

        second.hangUp()
        try await eventually("第二位走了") { rig.session.viewerCount == 1 }
        XCTAssertEqual(rig.stats?.videoFramesSent, 6, "走了的那位名下的三幅留着")
        XCTAssertEqual(rig.stats?.viewers, 1)

        try await rig.send(ReviewFrames.delta())
        try await rig.settle(first, videos: 4)
        try await eventually("发空了") { rig.stats?.backlog == .bytes(0) }
        XCTAssertEqual(rig.stats?.videoFramesSent, 7)

        first.hangUp()
        try await eventually("都走了") { rig.session.viewerCount == 0 }
        XCTAssertEqual(
            rig.stats,
            SinkLiveStats(
                videoFramesSent: 7, videoFramesDropped: 0, queueClears: 0, backlog: nil,
                backlogClearsAt: .bytes(1 << 20), viewers: 0),
            "都走了：累计留着，积压说不出")
        await rig.session.teardown()
    }

    /// 走 MSE 的观众：一个片段一幅，初始化段和格式消息不算。
    func testAnMSEViewerCountsOnePicturePerFragment() async throws {
        let rig = Rig()
        let viewer = try await rig.join(decoder: "mse")
        let deltas = [H264Fixtures.delta, H264Fixtures.delta2].map { H264Fixtures.annexB([$0]) }
        try await rig.send(
            H264Fixtures.video(H264Fixtures.keyframe64x48, keyframe: true),
            H264Fixtures.video(deltas[0], keyframe: false), H264Fixtures.video(deltas[1], keyframe: false))
        try await rig.settle(viewer, videos: 3)
        try await eventually("发空了") { rig.stats?.backlog == .bytes(0) }
        XCTAssertEqual(viewer.deliveredKinds.filter { $0 == "init" }.count, 1)
        XCTAssertEqual(rig.stats?.videoFramesSent, 3)
        await rig.session.teardown()
    }

    /// 「积压」说的是此刻积得最多的那一位，不是各位加起来。
    func testTheBacklogIsTheSlowestViewersNotTheSum() async throws {
        let rig = Rig()
        let slow = try await rig.join()
        let slower = try await rig.join()
        try await rig.send(ReviewFrames.key())
        try await rig.settle(slow, videos: 1)
        try await rig.settle(slower, videos: 1)
        try await eventually("都发空了") { rig.stats?.backlog == .bytes(0) }

        // 先堵住一位：它名下卡着一幅；再堵住另一位、再来一幅：先堵的那位积着两幅，后堵的积着一幅。
        slower.block()
        try await rig.send(ReviewFrames.delta(1000))
        try await eventually("第一幅卡在先堵的那位的网络上") { slower.parkedSends == 1 }
        try await rig.settle(slow, videos: 2)
        slow.block()
        try await rig.send(ReviewFrames.delta(1000))
        try await eventually("第二幅卡在后堵的那位的网络上") { slow.parkedSends == 1 }
        let one = 9 + 5 + 1000
        XCTAssertEqual(rig.stats?.backlog, .bytes(2 * one), "先堵的那位积着两幅")
        slow.unblock()
        slower.unblock()
        await rig.session.teardown()
    }

    /// 晚来的观众从留着的那一段接上时拿到的那几幅，也算发给了它。
    func testPicturesGivenFromTheKeptSegmentCountAsSentToTheLateViewer() async throws {
        let rig = Rig()
        let first = try await rig.join()
        try await rig.send(ReviewFrames.key(), ReviewFrames.delta())
        try await rig.settle(first, videos: 2)
        let late = try await rig.join()
        try await rig.settle(late, videos: 2)
        try await eventually("都发空了") { rig.stats?.backlog == .bytes(0) }
        XCTAssertEqual(rig.stats?.videoFramesSent, 4)
        await rig.session.teardown()
    }

    /// 会话收尾之后还读得出最后的累计（上层在收尾之后读最后一次、并进这一次投屏的总数）；收场时排着没发的
    /// 那几幅不算「丢」——是这一次投屏结束了。
    func testTheTotalsAreStillThereAfterTeardownAndWhatWasQueuedAtTheEndIsNotCountedAsDropped() async throws {
        let rig = Rig()
        let viewer = try await rig.join()
        try await rig.send(ReviewFrames.key(), ReviewFrames.delta())
        try await rig.settle(viewer, videos: 2)
        try await eventually("发空了") { rig.stats?.backlog == .bytes(0) }
        // 对面不读了，再来三幅：一幅卡在网络上，两幅排着。
        viewer.block()
        try await rig.send(ReviewFrames.delta(), ReviewFrames.delta(), ReviewFrames.delta())
        try await eventually("一幅卡在网络上") { viewer.parkedSends == 1 }
        XCTAssertEqual(rig.stats?.videoFramesSent, 3)

        await rig.session.teardown()
        let last = try XCTUnwrap(rig.stats)
        XCTAssertEqual(last.videoFramesSent, 3)
        XCTAssertEqual(last.videoFramesDropped, 0, "收场时排着的两幅不算丢")
        XCTAssertEqual(last.queueClears, 0)
        try await eventually("观众都收走了") { rig.session.viewerCount == 0 }
        XCTAssertEqual(rig.stats?.videoFramesSent, 3, "观众的连接都收了之后累计还在")
        XCTAssertEqual(rig.stats?.videoFramesDropped, 0)
        // 放开卡在网络上的那一下，不留一个永远挂着的发送任务。
        viewer.unblock()
    }
}
