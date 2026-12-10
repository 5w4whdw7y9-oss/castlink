import CastLinkCore
import CastLinkPorts
import Foundation
import XCTest

@testable import BrowserReceiver

/// 多观众会话里「留着的那一段画面」两头接起来：发下去的每一帧都过一遍 `BrowserJoinBacklog`，新连上的观众
/// 从它接上、不向内容源要关键帧；过了时限才连上的照旧要。
///
/// 要紧的是先后：取那一段、和现场的帧轮到这位观众，是两条路，中间没有先后保证——不管怎么交错，每位观众
/// 拿到的都得是从一个关键帧起、一帧不缺、一帧不重的一串。
final class BrowserMultiViewerBacklogTests: XCTestCase {
    private final class NoteLog: DiagnosticNotes, @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [DiagnosticNote] = []

        func record(_ note: DiagnosticNote) { lock.withLock { recorded.append(note) } }
        /// 某个主题下每一笔的字段，写成「名字=值」。
        func lines(_ topic: String) -> [[String]] {
            lock.withLock { recorded }.filter { $0.topic == topic }.map {
                $0.fields.map { "\($0.name)=\($0.value)" }
            }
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

    private struct Rig: Sendable {
        let listener = Listener()
        let clock = ManualMicroClock()
        let notes = NoteLog()
        let inputs = RecordedInputs()
        let session: BrowserMultiViewerSession

        init() {
            let clock = clock
            session = BrowserMultiViewerSession(
                listener: listener, format: .hd1080p30, nowMicros: { clock.now }, notes: notes)
            session.start()
            let (session, inputs) = (session, inputs)
            Task {
                for await event in session.inputEvents { inputs.record(event) }
                inputs.markFinished()
            }
        }

        /// 接入一个观众并走到「准备好了」：等会话为它记下「要了」或者「从留着的那一段接上了」（它是第 `ordinal`
        /// 个来的），要发给它的都发了。
        func join(
            _ ordinal: Int, decoder: String = "webcodecs", file: StaticString = #filePath, line: UInt = #line
        ) async throws -> GatedBrowserChannel {
            let channel = GatedBrowserChannel()
            let before = session.viewerCount
            listener.connect(channel)
            let session = session
            try await eventually("观众接入", file: file, line: line) { session.viewerCount == before + 1 }
            channel.push(#"{"type":"ready","decoder":"\#(decoder)","viewer":"v\#(ordinal)","h265":true}"#)
            let notes = notes
            try await eventually("第 \(ordinal) 位观众就绪", file: file, line: line) {
                (notes.lines("browser.keyframe.asked") + notes.lines("browser.keyframe.reused")).contains {
                    $0.first == "viewer=\(ordinal)"
                }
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
            XCTAssertEqual(channel.deliveredVideoKinds.count, videos, file: file, line: line)
        }
    }

    /// 带着号的帧：号写在时间戳里，线上原样带到观众那头。
    private static func frame(_ index: Int, key: Bool) -> MediaFrame {
        let slice = Data([key ? 0x65 : 0x41]) + Data(repeating: 0xAA, count: 24)
        var annexB = Data()
        for unit in key ? [ReviewFrames.sps, ReviewFrames.pps, slice] : [slice] {
            annexB += ReviewFrames.startCode + unit
        }
        return .video(VideoFrame(codec: .h264, annexB: annexB, ptsNanos: Int64(index) * 1000, keyframe: key))
    }

    /// 这位观众收到的画面，按先后：每条的号和是不是关键帧。
    private static func pictures(_ channel: GatedBrowserChannel) -> [(index: Int, key: Bool)] {
        channel.delivered.compactMap { message in
            guard case .binary(let data) = message,
                case .video(let packet)? = try? BrowserWire.decodeMedia(data)
            else { return nil }
            return (Int(packet.timestampMicros), packet.keyframe)
        }
    }

    /// 第二位观众在关键帧到了之后 1.3 秒连上：最近那个关键帧和它之后的每一帧原样给它，它当场起解；没有再向
    /// 内容源要。之后来的帧两位都只收到一遍。
    func testAViewerJoiningWithinTwoSecondsOfTheKeyframeStartsFromTheKeptFramesWithoutAsking() async throws {
        let rig = Rig()
        let first = try await rig.join(1)
        try await eventually("第一位要了一次") { rig.inputs.keyframeRequests == 1 }
        try await rig.send(Self.frame(1, key: true), Self.frame(2, key: false), Self.frame(3, key: false))
        try await rig.settle(first, videos: 3)

        rig.clock.advance(seconds: 1.3)
        let second = try await rig.join(2)
        try await rig.settle(second, videos: 3)
        XCTAssertEqual(Self.pictures(second).map(\.index), [1, 2, 3])
        XCTAssertEqual(Self.pictures(second).map(\.key), [true, false, false])

        try await rig.send(Self.frame(4, key: false))
        try await rig.settle(first, videos: 4)
        try await rig.settle(second, videos: 4)
        XCTAssertEqual(Self.pictures(first).map(\.index), [1, 2, 3, 4])
        XCTAssertEqual(Self.pictures(second).map(\.index), [1, 2, 3, 4])

        XCTAssertEqual(rig.notes.lines("browser.keyframe.asked"), [["viewer=1", "why=join"]])
        let bytes = [Self.frame(1, key: true), Self.frame(2, key: false), Self.frame(3, key: false)]
            .reduce(0) { total, frame in
                guard case .video(let video) = frame else { return total }
                return total + video.annexB.count
            }
        XCTAssertEqual(
            rig.notes.lines("browser.keyframe.reused"),
            [["viewer=2", "frames=3", "bytes=\(bytes)", "ageMs=1300"]])
        await rig.session.teardown()
        try await eventually("输入流收尾") { rig.inputs.finished }
        XCTAssertEqual(rig.inputs.keyframeRequests, 1, "从头到尾只向内容源要了一次")
    }

    /// 真机上一遍的时间线：三位观众在 +0、+179 毫秒、+1328 毫秒先后连上。第一位要的关键帧到了之后，
    /// 后两位都从留着的那一段接上——一共只要了一次（原来是三次，手机为它们重建了三次编码器）。
    func testThreeViewersJoiningWithinASecondAndAThirdCostOneRequest() async throws {
        let rig = Rig()
        let first = try await rig.join(1)
        rig.clock.advance(seconds: 0.08)
        try await rig.send(Self.frame(1, key: true), Self.frame(2, key: false))
        try await rig.settle(first, videos: 2)

        rig.clock.advance(seconds: 0.099)
        let second = try await rig.join(2)
        try await rig.send(Self.frame(3, key: false))
        rig.clock.advance(seconds: 1.149)
        let third = try await rig.join(3)
        try await rig.send(Self.frame(4, key: false))

        for viewer in [first, second, third] {
            try await rig.settle(viewer, videos: 4)
            XCTAssertEqual(Self.pictures(viewer).map(\.index), [1, 2, 3, 4])
        }
        XCTAssertEqual(rig.notes.lines("browser.keyframe.asked"), [["viewer=1", "why=join"]])
        XCTAssertEqual(
            rig.notes.lines("browser.keyframe.reused").map { Array($0.prefix(2)) + [$0[3]] },
            [["viewer=2", "frames=2", "ageMs=99"], ["viewer=3", "frames=3", "ageMs=1248"]])
        await rig.session.teardown()
        try await eventually("输入流收尾") { rig.inputs.finished }
        XCTAssertEqual(rig.inputs.keyframeRequests, 1)
    }

    /// 关键帧到了 2 秒之后才连上的：手里那一段不给了，照旧向内容源要；要来的关键帧到了，从它起。
    func testAViewerJoiningMoreThanTwoSecondsAfterTheKeyframeAsksAsBefore() async throws {
        let rig = Rig()
        let first = try await rig.join(1)
        try await rig.send(Self.frame(1, key: true), Self.frame(2, key: false))
        try await rig.settle(first, videos: 2)

        rig.clock.advance(seconds: 2.001)
        let second = try await rig.join(2)
        XCTAssertEqual(
            rig.notes.lines("browser.keyframe.asked"), [["viewer=1", "why=join"], ["viewer=2", "why=join"]])
        XCTAssertEqual(rig.notes.lines("browser.keyframe.reused"), [])
        try await rig.send(Self.frame(3, key: false), Self.frame(4, key: true), Self.frame(5, key: false))
        try await rig.settle(second, videos: 2)
        XCTAssertEqual(Self.pictures(second).map(\.index), [4, 5], "增量帧接不上，从要来的关键帧起")
        try await rig.settle(first, videos: 5)

        // 新的关键帧到了：从它重新留。马上再来一位，从它接上。
        let third = try await rig.join(3)
        try await rig.settle(third, videos: 2)
        XCTAssertEqual(Self.pictures(third).map(\.index), [4, 5])
        XCTAssertEqual(rig.notes.lines("browser.keyframe.reused").map { $0[0] }, ["viewer=3"])
        await rig.session.teardown()
        try await eventually("输入流收尾") { rig.inputs.finished }
        XCTAssertEqual(rig.inputs.keyframeRequests, 2)
    }

    /// 「从留着的那一段接上」和「要了」这两种记录一条会话合起来只记头 40 笔：页面可以不停地重新说「准备好了」，
    /// 不能它说一次就记一笔。
    func testReuseAndAskNotesShareTheSameCapOfForty() async throws {
        let rig = Rig()
        let viewer = try await rig.join(1)
        try await rig.send(Self.frame(1, key: true))
        try await rig.settle(viewer, videos: 1)
        for _ in 0..<45 {
            viewer.push(#"{"type":"ready","decoder":"webcodecs","viewer":"v1","h265":true}"#)
        }
        viewer.push(#"{"type":"ping","t0":1}"#)
        try await eventually("那 45 次都处理完了") { viewer.deliveredTexts(ofType: "pong").count == 1 }
        XCTAssertEqual(rig.notes.lines("browser.keyframe.asked").count, 1)
        XCTAssertEqual(rig.notes.lines("browser.keyframe.reused").count, 39, "连同要的那一笔一共 40 笔")
        // 记不记是一回事，接还是照接：最后一次「准备好了」之后那一幅又给了它一遍（前面几次排着没发的会被后一次
        // 清掉，所以只看至少多了一条）。
        try await eventually("最后一次也从那一段接上了") { viewer.deliveredVideoKinds.count >= 2 }
        await rig.session.teardown()
    }

    /// 另起一个任务一帧接一帧地发 `total` 帧（每 40 帧一个关键帧），每 `pause` 帧让一次。
    private static func sending(_ total: Int, to session: BrowserMultiViewerSession, pausingEvery pause: Int)
        -> Task<Void, any Error>
    {
        Task { try await sendAll(total, to: session, pausingEvery: pause) }
    }

    private static func sendAll(_ total: Int, to session: BrowserMultiViewerSession, pausingEvery pause: Int)
        async throws
    {
        for index in 1...total {
            try await session.send(frame(index, key: index % 40 == 1))
            if index % pause == 0 { await Task.yield() }
        }
    }

    /// 一边一帧接一帧地发，一边不停有观众连上、说「准备好了」。不管这两头怎么交错：每位观众拿到的画面都是从
    /// 一个关键帧起、号一个挨一个（不缺、不重、不倒）的一串，一直到最后一帧。
    func testViewersJoiningWhileFramesFlowEachGetOneUnbrokenRunFromAKeyframe() async throws {
        for round in 0..<6 {
            let rig = Rig()
            let total = 480
            // 发帧的那一段单写成一个函数、任务里只调它：闭包里直接写循环、又捕获外面循环的变量时，Mac 上的
            // 编译器（Apple Swift 6.3.3）报「region-based isolation checker does not understand」，编不过。
            let sender = Self.sending(total, to: rig.session, pausingEvery: 3 + round)
            var channels: [GatedBrowserChannel] = []
            for viewer in 0..<10 {
                let channel = GatedBrowserChannel()
                rig.listener.connect(channel)
                channel.push(#"{"type":"ready","decoder":"webcodecs","viewer":"v\#(viewer)","h265":true}"#)
                channels.append(channel)
                try await Task.sleep(nanoseconds: UInt64(100_000 * (1 + (viewer + round) % 4)))
            }
            try await sender.value
            // 每位都说过「准备好了」之后再发收尾的三帧（最后一帧是关键帧：这时候才就绪的也接得上）。
            for channel in channels {
                try await eventually("第 \(round) 轮：每位观众都就绪了") {
                    channel.deliveredTexts(ofType: "format").count == 1
                }
            }
            try await rig.send(
                Self.frame(total + 1, key: false), Self.frame(total + 2, key: true),
                Self.frame(total + 3, key: false))
            for (viewer, channel) in channels.enumerated() {
                try await eventually("第 \(round) 轮：第 \(viewer) 位收到最后一帧") {
                    Self.pictures(channel).last?.index == total + 3
                }
                let got = Self.pictures(channel)
                XCTAssertEqual(got.first?.key, true, "第 \(round) 轮第 \(viewer) 位：从关键帧起")
                let start = got.first?.index ?? 0
                XCTAssertEqual(
                    got.map(\.index), Array(start...(total + 3)),
                    "第 \(round) 轮第 \(viewer) 位：号要一个挨一个")
                if got.map(\.index) != Array(start...(total + 3)) { break }
            }
            await rig.session.teardown()
        }
    }
}
