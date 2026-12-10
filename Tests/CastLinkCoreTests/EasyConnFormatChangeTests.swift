import CastLinkCore
import CastLinkPorts
import EasyConnProtocol
import EasyConnSink
import Foundation
import XCTest

@testable import Simulation

/// 亿连宿：编码尺寸和应答给车机的尺寸对不上的画面，一帧都不发；车机在会话中途改尺寸时，
/// 画面和触控一起在新尺寸的第一帧上切换。
///
/// 背景（真接收端实测）：车机拿手机应答的尺寸开解码器、校验首帧。重连后车机要的尺寸变了而手机还按
/// 旧尺寸出帧时，车机每一帧都报尺寸不符，全程黑屏；同一条连接上再来一次视频配置时，以前是一收到就把
/// 触控换算切到新尺寸，而画面还是旧的，两者脱节。
///
/// 这里直接对会话送帧（不经编排器），虚拟车机开着首帧尺寸校验，并记下视频这一路按先后发生的事。
final class EasyConnFormatChangeTests: XCTestCase {
    private struct Rig {
        let car: VirtualEasyConnCar
        let env: RuntimeEnv
        let notes = RecordingNotes()
        // 再次邀请同一台车机前的冷却不是这里要看的，时钟又不走：关掉。
        let sink = EasyConnReverseSink(inviteCooldown: nil)
        let peer = DiscoveredPeer(id: "car:10930", name: "亿连车机", sinkID: SinkID("easyconn.reverse"))

        /// 车机要宽屏车机的半屏 1908×672（应答 1904×672，视图 1904×672、左右各留 2 像素），一直拉帧。
        init() {
            car = VirtualEasyConnCar(
                width: 1908, height: 672, pullCount: 1_000_000, enforceFirstFrameCheck: true,
                reconnectable: true)
            env = RuntimeEnv(
                clock: VirtualClock(), random: DeterministicRandom(), fabric: InMemoryFabric(), notes: notes)
            car.start(env: env)
        }

        func connect() async throws -> any SinkSession {
            let (sink, peer, env) = (self.sink, self.peer, self.env)
            return try await withTimeout("连上虚拟车机", seconds: 10) {
                try await sink.connect(to: peer, env: env)
            }
        }

        /// 等车机的视频时间线走到这么多条，返回当时的全部。
        func timeline(_ count: Int, _ what: String) async throws -> [String] {
            let car = self.car
            try await waitUntil(what) { await car.mirror.videoTimeline.count >= count }
            return await car.mirror.videoTimeline
        }
    }

    /// 带参数集的关键帧，参数集里写的编码尺寸就是给的宽高。
    private func keyframe(_ width: Int, _ height: Int) -> MediaFrame {
        .video(
            VideoFrame(
                codec: .h264, annexB: SyntheticH264.keyframe(displayWidth: width, displayHeight: height),
                ptsNanos: 0, keyframe: true))
    }

    /// 不带参数集的关键帧。
    private func bareKeyframe() -> MediaFrame {
        .video(
            VideoFrame(
                codec: .h264, annexB: Data([0, 0, 0, 1, 0x65, 0x88, 0x01]), ptsNanos: 0, keyframe: true))
    }

    /// 不带参数集的增量帧。
    private func delta() -> MediaFrame {
        .video(
            VideoFrame(
                codec: .h264, annexB: Data([0, 0, 0, 1, 0x41, 0x9A, 0x01]), ptsNanos: 0, keyframe: false))
    }

    /// 把会话回传的每一次「按下」的位置依次记下来。
    private final class Touches: @unchecked Sendable {
        private let lock = NSLock()
        private var points: [NormalizedPoint] = []

        init(_ session: any SinkSession) {
            let events = session.inputEvents
            Task {
                for await event in events {
                    if case .touch(let touch) = event, touch.phase == .began {
                        self.lock.withLock { self.points.append(touch.point) }
                    }
                }
            }
        }

        func next(_ count: Int, _ what: String) async throws -> NormalizedPoint {
            try await waitUntil(what) {
                self.lock.withLock { self.points.count >= count }
            }
            return lock.withLock { points[count - 1] }
        }
    }

    /// 把会话回传的每一次触控依次记成一行：「按下#槽位@x,y」之类。
    private final class TouchLog: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []

        init(_ session: any SinkSession) {
            let events = session.inputEvents
            Task {
                for await event in events {
                    guard case .touch(let touch) = event else { continue }
                    let phase: String
                    switch touch.phase {
                    case .began: phase = "按下"
                    case .moved: phase = "移动"
                    case .ended: phase = "抬起"
                    case .cancelled: phase = "取消"
                    }
                    let line = String(
                        format: "%@#%d@%.3f,%.3f", phase, touch.pointerID, touch.point.x, touch.point.y)
                    self.lock.withLock { self.lines.append(line) }
                }
            }
        }

        var events: [String] { lock.withLock { lines } }

        func wait(_ count: Int, _ what: String) async throws -> [String] {
            try await waitUntil(what) { self.events.count >= count }
            return events
        }
    }

    /// 把会话报出来的格式依次记下来。
    private final class Formats: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [NegotiatedFormat] = []
        private var ended = false

        init(_ session: any SinkSession) {
            let changes = session.formatChanges
            Task {
                for await format in changes { self.lock.withLock { self.values.append(format) } }
                self.lock.withLock { self.ended = true }
            }
        }

        /// 到这一刻读到的。流是后台任务在读的，只拿来等（`waitUntil`），不当场核对。
        var sizes: [String] { lock.withLock { values.map { "\($0.width)×\($0.height)" } } }
        var hasEnded: Bool { lock.withLock { ended } }

        /// 会话收尾、流到头之后读到的全部取值：「没有另报」这时才说得出。
        func wholeSizes(afterEnding session: any SinkSession) async throws -> [String] {
            await session.teardown()
            try await waitUntil("格式的流到头", timeoutSeconds: 10) { self.hasEnded }
            return sizes
        }
    }

    // MARK: - 尺寸对不上的画面不发

    /// 源按别的尺寸出的关键帧（连同跟在它后面的增量帧）不发给车机；来了尺寸对的关键帧才接着发。
    /// 车机那头一帧被拒的都没有——以前是发过去让车机一帧一帧地拒。
    func testFramesEncodedAtAnotherSizeAreNeverSent() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        XCTAssertEqual(session.negotiated.width, 1904)
        XCTAssertEqual(session.negotiated.height, 672)

        try await session.send(keyframe(1280, 720))
        try await session.send(delta())
        try await session.send(delta())
        // 只有宽对、只有高对的也不行。
        try await session.send(keyframe(1904, 720))
        try await session.send(delta())
        try await session.send(keyframe(1280, 672))
        try await session.send(delta())
        try await session.send(keyframe(1904, 672))
        try await session.send(delta())

        let timeline = try await rig.timeline(3, "尺寸对的关键帧和它后面的增量帧到了车机")
        XCTAssertEqual(timeline, ["应答 1904×672", "关键帧 1904×672", "帧"], "别的尺寸的七帧没有出现在车机那头")
        let rejected = await rig.car.mirror.rejectedFrames
        XCTAssertEqual(rejected, 0)
        await session.teardown()
    }

    /// 没有参数集的帧判断不了尺寸，照旧放行（合成的测试码流就是这样）。
    func testFramesWithoutParameterSetsStillPass() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        try await session.send(bareKeyframe())
        try await session.send(delta())
        let timeline = try await rig.timeline(3, "两帧都到了车机")
        XCTAssertEqual(timeline, ["应答 1904×672", "帧", "帧"])
        await session.teardown()
    }

    /// 参数集是占位的（只有几个字节，读不到宽高）的关键帧同样判断不了，照旧放行。车机那种读法会接着
    /// 往后面的 NAL 里读、算出一个与码流无关的尺寸；手机这头不拿那个数去拦画面。
    func testAKeyframeWhoseParameterSetIsTooShortToReadStillPasses() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        let start = Data([0, 0, 0, 1])
        let annexB =
            start + Data([0x67, 0x42, 0x00, 0x1F, 0xAB]) + start + Data([0x68, 0xCE, 0x3C, 0x80]) + start
            + Data([0x65, 0x88, 0x01])
        XCTAssertNotNil(EasyConnFirstFrameCheck.codedSize(firstFrame: annexB), "车机的读法照样算出一个数")
        try await session.send(.video(VideoFrame(codec: .h264, annexB: annexB, ptsNanos: 0, keyframe: true)))
        try await session.send(delta())
        let timeline = try await rig.timeline(3, "两帧都到了车机")
        XCTAssertEqual(timeline.count, 3)
        XCTAssertEqual(timeline.last, "帧")
        await session.teardown()
    }

    // MARK: - 一条会话的第一帧必须是关键帧

    /// 会话建好之后、第一个关键帧之前到的增量帧不发：车机的解码器是空的，没有参数集的帧它当首帧校验、
    /// 一律拒掉（掉线前后源攒下的帧就是这样到的）。关键帧一到，从它开始照常发。
    func testDeltasBeforeTheFirstKeyframeOfASessionAreNotSent() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        try await session.send(delta())
        try await session.send(delta())
        try await session.send(keyframe(1904, 672))
        try await session.send(delta())
        let timeline = try await rig.timeline(3, "关键帧和它后面的增量帧到了车机")
        XCTAssertEqual(timeline, ["应答 1904×672", "关键帧 1904×672", "帧"])
        let rejected = await rig.car.mirror.rejectedFrames
        XCTAssertEqual(rejected, 0, "以前那两帧会发过去，被车机的首帧校验拒掉")
        await session.teardown()
    }

    // MARK: - 超过单帧大小上限的帧

    /// 单帧上限按协商宽高计算（1904×672 为 3 × 1904 × 672 / 2 = 1 919 232 字节），超限帧接收端会出错。
    /// 比它大的帧不发；它后面的增量帧缺了参考，也不发，直到下一个关键帧；同时向源要一个关键帧，并记一笔。
    /// 正好等于上限的照发。
    func testAFrameLargerThanTheCarsBufferIsNotSentNorAreTheDeltasAfterIt() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        let limit = 3 * 1904 * 672 / 2
        let keyframeRequests = Counter()
        let events = session.inputEvents
        Task {
            for await event in events where event == .keyframeRequest { keyframeRequests.add() }
        }
        func bigDelta(_ bytes: Int) -> MediaFrame {
            // 一个增量片：4 字节起始码、NAL 头，其余用 0xAA 填满（里面不会凑出起始码）。
            let annexB = Data([0, 0, 0, 1, 0x41]) + Data(repeating: 0xAA, count: bytes - 5)
            return .video(VideoFrame(codec: .h264, annexB: annexB, ptsNanos: 0, keyframe: false))
        }

        try await session.send(keyframe(1904, 672))
        try await session.send(bigDelta(limit))
        _ = try await rig.timeline(3, "关键帧和正好等于上限的那一帧到了车机")
        try await session.send(bigDelta(limit + 1))
        try await session.send(delta())
        try await session.send(delta())
        try await session.send(keyframe(1904, 672))
        try await session.send(delta())

        let timeline = try await rig.timeline(5, "下一个关键帧和它后面的增量帧到了车机")
        XCTAssertEqual(
            timeline, ["应答 1904×672", "关键帧 1904×672", "帧", "关键帧 1904×672", "帧"],
            "超限的那一帧和它后面的两个增量帧没有发")
        try await waitUntil("向源要了关键帧") { keyframeRequests.value == 1 }
        let oversized = rig.notes.notes(about: "easyconn.video.oversized")
        XCTAssertEqual(oversized.count, 1)
        XCTAssertEqual(oversized.first?["bytes"], "\(limit + 1)")
        XCTAssertEqual(oversized.first?["limit"], "\(limit)")
        await session.teardown()
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func add() { lock.withLock { count += 1 } }
        var value: Int { lock.withLock { count } }
    }

    // MARK: - 会话中途车机改尺寸

    /// 车机在同一条连接上再发一次视频配置（1280×720）：
    /// - 应答新尺寸，会话的 `negotiated` 和 `formatChanges` 都换成新格式；
    /// - 从应答起，旧尺寸的画面（增量帧、关键帧）一帧都不再发；
    /// - 触控在新尺寸的第一帧送出之前照旧按旧视图换算，从那一帧起按新视图换算。
    func testAMidSessionResizeSwitchesPictureAndTouchTogether() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        let touches = Touches(session)
        let formats = Formats(session)

        try await session.send(keyframe(1904, 672))
        try await session.send(delta())
        _ = try await rig.timeline(3, "旧尺寸的两帧到了车机")
        // 旧布局：视图 1904×672，手指在正中点一下。
        await rig.car.touchDown(viewX: 952, viewY: 336)
        await rig.car.touch(.up, viewX: 952, viewY: 336)
        var point = try await touches.next(1, "改尺寸之前的触控")
        XCTAssertEqual(point.x, 0.5, accuracy: 1e-9)
        XCTAssertEqual(point.y, 0.5, accuracy: 1e-9)

        let replied = try await withTimeout("手机应答第二次视频配置", seconds: 10) {
            await rig.car.reconfigure(width: 1280, height: 720)
        }
        XCTAssertTrue(try XCTUnwrap(replied) == (1280, 720), "应答的是新尺寸")
        XCTAssertEqual(session.negotiated.width, 1280)
        XCTAssertEqual(session.negotiated.height, 720)
        try await waitUntil("新格式报了出来") { formats.sizes == ["1904×672", "1280×720"] }

        // 源还没换过来：继续来的旧尺寸的帧都不发——增量帧、不带参数集的关键帧（没有尺寸可核对，
        // 但这时一定是旧尺寸的）、带参数集的关键帧。
        try await session.send(delta())
        try await session.send(bareKeyframe())
        try await session.send(delta())
        try await session.send(keyframe(1904, 672))
        try await session.send(delta())
        // 屏上还是旧画面，车机也还按旧布局报触控：照旧换算。
        await rig.car.touchDown(viewX: 476, viewY: 168)
        await rig.car.touch(.up, viewX: 476, viewY: 168)
        point = try await touches.next(2, "应答之后、新画面之前的触控")
        XCTAssertEqual(point.x, 0.25, accuracy: 1e-9)
        XCTAssertEqual(point.y, 0.25, accuracy: 1e-9)

        // 源换过来了：新尺寸的关键帧和它后面的帧照常发。
        try await session.send(keyframe(1280, 720))
        try await session.send(delta())
        let timeline = try await rig.timeline(6, "新尺寸的两帧到了车机")
        XCTAssertEqual(
            timeline,
            ["应答 1904×672", "关键帧 1904×672", "帧", "应答 1280×720", "关键帧 1280×720", "帧"],
            "应答新尺寸之后，车机收到的第一帧就是新尺寸的关键帧")
        // 新布局：视图 1280×720，没有留边。
        await rig.car.touchDown(viewX: 320, viewY: 540)
        point = try await touches.next(3, "新画面之后的触控")
        XCTAssertEqual(point.x, 0.25, accuracy: 1e-9)
        XCTAssertEqual(point.y, 0.75, accuracy: 1e-9)

        let rejected = await rig.car.mirror.rejectedFrames
        XCTAssertEqual(rejected, 0)
        await session.teardown()
        try await waitUntil("会话收尾，格式的订阅结束") { formats.hasEnded }
    }

    /// 改尺寸时还按着的手指：屏上换成新画面的那一刻（第一个新尺寸的关键帧发出），它们在手机那头被放开
    /// （「取消」，位置是各自最后报的位置）——它们是在旧画面上按下的，之后车机按新布局报的坐标接着往上送
    /// 会跳。车机那头这几根手指还按着：直到各自抬起，它们的移动和抬起都不再往上送；重新按下才是新的一次。
    /// 在那之前（应答了、新画面还没到）屏上还是旧画面，按着的手指照旧。
    func testFingersHeldAcrossAResizeAreReleasedWhenTheNewPictureStarts() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        let log = TouchLog(session)
        try await session.send(keyframe(1904, 672))
        _ = try await rig.timeline(2, "旧尺寸的关键帧到了车机")

        await rig.car.touch(.down, viewX: 952, viewY: 336)
        await rig.car.touch(.down, viewX: 476, viewY: 168, slot: 1)
        // 第三根点了一下就抬起：换画面时它不在按着的手指里。
        await rig.car.touch(.down, viewX: 1428, viewY: 504, slot: 2)
        await rig.car.touch(.up, viewX: 1428, viewY: 504, slot: 2)
        _ = try await withTimeout("手机应答第二次视频配置", seconds: 10) {
            await rig.car.reconfigure(width: 1280, height: 720)
        }
        // 新画面还没到：旧布局下的移动照常送。
        await rig.car.touch(.move, viewX: 1428, viewY: 336)
        var events = try await log.wait(5, "三次按下、一次抬起和一次移动")
        XCTAssertEqual(
            events,
            [
                "按下#0@0.500,0.500", "按下#1@0.250,0.250", "按下#2@0.750,0.750", "抬起#2@0.750,0.750",
                "移动#0@0.750,0.500",
            ])

        try await session.send(keyframe(1280, 720))
        _ = try await rig.timeline(4, "新尺寸的关键帧到了车机")
        events = try await log.wait(7, "两根手指被放开")
        XCTAssertEqual(Array(events.suffix(2)), ["取消#0@0.750,0.500", "取消#1@0.250,0.250"])

        // 车机那头两根手指还按着，接着报移动、抬起：都不往上送。
        await rig.car.touch(.move, viewX: 640, viewY: 360)
        await rig.car.touch(.up, viewX: 640, viewY: 360)
        await rig.car.touch(.move, viewX: 100, viewY: 100, slot: 1)
        // 第一根重新按下：新的一次，按新视图换算。
        await rig.car.touch(.down, viewX: 320, viewY: 540)
        await rig.car.touch(.up, viewX: 320, viewY: 540)
        // 第二根没有报抬起就又报了按下：按下总是新的一次，照送。
        await rig.car.touch(.down, viewX: 640, viewY: 360, slot: 1)
        events = try await log.wait(10, "新的两次按下")
        XCTAssertEqual(
            Array(events.suffix(3)), ["按下#0@0.250,0.750", "抬起#0@0.250,0.750", "按下#1@0.500,0.500"],
            "被放开的手指此后的移动和抬起没有往上送")
        XCTAssertEqual(events.count, 10, "已经抬起的那一根没有被再「取消」一次")
        await session.teardown()
    }

    /// 改了尺寸、新画面还没到，车机又发了一次配置（码流尺寸和上一次要的一样，屏区宽了几个像素）：
    /// 屏上还是最早的画面，触控接着按最早的视图换算；新画面到了才换，换成最后这一次的视图。
    func testASecondReconfigurationBeforeTheNewPictureStillWaitsForIt() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        let touches = Touches(session)
        try await session.send(keyframe(1904, 672))
        _ = try await rig.timeline(2, "旧尺寸的关键帧到了车机")

        for width in [1280, 1284] {
            let replied = try await withTimeout("手机应答视频配置", seconds: 10) {
                await rig.car.reconfigure(width: width, height: 720)
            }
            XCTAssertTrue(try XCTUnwrap(replied) == (1280, 720))
        }
        await rig.car.touchDown(viewX: 476, viewY: 168)
        await rig.car.touch(.up, viewX: 476, viewY: 168)
        var point = try await touches.next(1, "新画面之前的触控")
        XCTAssertEqual(point.x, 0.25, accuracy: 1e-9, "屏上还是 1904×672 的画面，按它的视图换算")
        XCTAssertEqual(point.y, 0.25, accuracy: 1e-9)

        try await session.send(keyframe(1280, 720))
        _ = try await rig.timeline(5, "新尺寸的关键帧到了车机")
        // 新布局：1284 宽的屏区里放 1280×720 的视图，左右各留 2 像素。（留边和旧布局碰巧一样，所以连视图
        // 尺寸一起核：时间线上看到这一帧的时候布局已经换完了。）
        let (view, size) = await (rig.car.mirror.viewOffset, rig.car.mirror.viewSize)
        XCTAssertTrue(try XCTUnwrap(view) == (2, 0))
        XCTAssertTrue(try XCTUnwrap(size) == (1280, 720), "车机的布局换到了新尺寸")
        await rig.car.touchDown(viewX: 320, viewY: 540)
        point = try await touches.next(2, "新画面之后的触控")
        XCTAssertEqual(point.x, 0.25, accuracy: 1e-9)
        XCTAssertEqual(point.y, 0.75, accuracy: 1e-9)
        await session.teardown()
    }

    /// 码流尺寸没变、只是视图挪了位置（屏区宽了两个像素，留边从 2 变成 3）：视图当场换，
    /// 按着的手指也当场放开。配置和原来一模一样时什么都不动，按着的手指接着用。
    func testAReconfigurationThatOnlyMovesTheViewReleasesHeldFingersAtOnce() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        let log = TouchLog(session)
        try await session.send(keyframe(1904, 672))
        _ = try await rig.timeline(2, "关键帧到了车机")

        await rig.car.touch(.down, viewX: 952, viewY: 336)
        _ = try await withTimeout("手机应答一模一样的配置", seconds: 10) {
            await rig.car.reconfigure(width: 1908, height: 672)
        }
        await rig.car.touch(.move, viewX: 1428, viewY: 336)
        var events = try await log.wait(2, "按下和移动")
        XCTAssertEqual(events, ["按下#0@0.500,0.500", "移动#0@0.750,0.500"], "配置没变，手指照旧")

        _ = try await withTimeout("手机应答宽了两个像素的配置", seconds: 10) {
            await rig.car.reconfigure(width: 1910, height: 672)
        }
        events = try await log.wait(3, "手指被放开")
        XCTAssertEqual(events.last, "取消#0@0.750,0.500")
        await rig.car.touch(.move, viewX: 952, viewY: 336)
        await rig.car.touch(.up, viewX: 952, viewY: 336)
        await rig.car.touch(.down, viewX: 476, viewY: 504)
        events = try await log.wait(4, "重新按下")
        XCTAssertEqual(events.last, "按下#0@0.250,0.750", "新留边（3 像素）下换算仍然准")
        XCTAssertEqual(events.count, 4)
        await session.teardown()
    }

    /// 车机再发的配置换算出来的码流尺寸没有变（屏区只差了两个像素）：画面不用拦，照常发；
    /// 不报格式变化。
    func testAReconfigurationThatKeepsTheStreamSizeDoesNotInterruptThePicture() async throws {
        let rig = Rig()
        let session = try await rig.connect()
        let formats = Formats(session)
        try await session.send(keyframe(1904, 672))
        _ = try await rig.timeline(2, "关键帧到了车机")

        let replied = try await withTimeout("手机应答第二次视频配置", seconds: 10) {
            await rig.car.reconfigure(width: 1910, height: 672)
        }
        XCTAssertTrue(try XCTUnwrap(replied) == (1904, 672), "码流尺寸没变")
        try await session.send(delta())
        let timeline = try await rig.timeline(4, "增量帧照常到了车机")
        XCTAssertEqual(timeline, ["应答 1904×672", "关键帧 1904×672", "应答 1904×672", "帧"])
        let sizes = try await formats.wholeSizes(afterEnding: session)
        XCTAssertEqual(sizes, ["1904×672"], "格式没变，不另报")
    }

    /// 车机改尺寸时，待发队列里还排着旧尺寸的帧（车机一直没来拉）：应答新尺寸之后这些帧不再发，
    /// 车机之后拉到的第一帧就是新尺寸的关键帧。这里用手工车机——由用例决定什么时候拉帧。
    func testFramesStillQueuedWhenTheCarResizesAreNotSent() async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
        let listener = try fabric.listen(on: TransportEndpoint("car:10930"))
        func config(_ width: Int, _ height: Int) -> Data {
            EasyConnFraming.control(
                0x10, EasyConnCapture.encode(EasyConnCapture.Config(width: width, height: height)))
        }
        let first = config(1908, 672)
        let bringingUp = Task { () -> (ctrl: any Transport, media: any Transport)? in
            for await invite in listener.connections {
                guard let channels = await EasyConnReverseEdgeTests.bringUpCar(fabric, invite) else {
                    return nil
                }
                try? await channels.ctrl.send(first)
                return (channels.ctrl, channels.media)
            }
            return nil
        }
        // 不预取：车机不拉，一帧都不上线，全排在队里。
        let sink = EasyConnReverseSink(prefetch: 0, pullHoldNanos: 0)
        let peer = DiscoveredPeer(id: "car:10930", name: "手工车机", sinkID: SinkID("easyconn.reverse"))
        let session = try await withTimeout("连上手工车机", seconds: 10) {
            try await sink.connect(to: peer, env: env)
        }
        let broughtUp = await bringingUp.value
        let channels = try XCTUnwrap(broughtUp)
        let ctrl = ChannelReader(channels.ctrl)
        let media = ChannelReader(channels.media)
        _ = try await withTimeout("第一次配置的应答", seconds: 10) { try await ctrl.nextControl() }

        try await session.send(keyframe(1904, 672))
        try await session.send(delta())
        try await session.send(delta())

        try await channels.ctrl.send(config(1280, 720))
        let reply = try await withTimeout("第二次配置的应答", seconds: 10) { try await ctrl.nextControl() }
        XCTAssertEqual(reply?.command, 0x11)
        XCTAssertEqual(session.negotiated.width, 1280)
        try await session.send(keyframe(1280, 720))

        try await channels.media.send(EasyConnFraming.control(0x72))
        let pulled = try await withTimeout("车机拉到一帧", seconds: 10) { await media.readPulledFrame() }
        let size = EasyConnFirstFrameCheck.codedSize(firstFrame: try XCTUnwrap(pulled))
        XCTAssertTrue(try XCTUnwrap(size) == (1280, 720), "拉到的第一帧是新尺寸的关键帧，实际 \(String(describing: size))")
        await session.teardown()
    }

    // MARK: - 重连后车机要的尺寸变了

    /// 车机下一次按另一个尺寸来连：新会话应答新尺寸；上一条会话留下的旧尺寸的关键帧不发
    /// （补发缓存的关键帧也不会补旧尺寸的），新尺寸的关键帧一到就过得了车机的首帧校验。
    func testAfterReconnectingAtAnotherSizeOnlyTheNewSizeIsSent() async throws {
        let rig = Rig()
        let first = try await rig.connect()
        try await first.send(keyframe(1904, 672))
        _ = try await rig.timeline(2, "第一条会话的关键帧到了车机")
        await first.teardown()
        rig.car.setRequestedSize(width: 1280, height: 720)

        let second = try await rig.connect()
        XCTAssertEqual(second.negotiated.width, 1280)
        XCTAssertEqual(second.negotiated.height, 720)
        // 源还没换过来时出的旧尺寸的帧。
        try await second.send(keyframe(1904, 672))
        try await second.send(delta())
        try await second.send(keyframe(1280, 720))
        try await second.send(delta())

        let timeline = try await rig.timeline(5, "新尺寸的两帧到了车机")
        XCTAssertEqual(
            timeline, ["应答 1904×672", "关键帧 1904×672", "应答 1280×720", "关键帧 1280×720", "帧"])
        let rejected = await rig.car.mirror.rejectedFrames
        XCTAssertEqual(rejected, 0, "新会话的首帧校验一帧都没拒")
        await second.teardown()
    }
}
