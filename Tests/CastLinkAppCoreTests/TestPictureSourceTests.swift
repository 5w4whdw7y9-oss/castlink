import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import EasyConnProtocol
import Foundation
import Simulation
import XCTest

/// 画画的人被叫到的每一次：要多大、第几帧。
private final class PainterLog: @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [[Int]] = []
    private var refused: Set<Int> = []

    var asked: [[Int]] { lock.withLock { calls } }
    /// 第 `index` 帧画不出来（返回 nil）。
    func refuse(_ index: Int) { lock.withLock { _ = refused.insert(index) } }

    var painter: TestPicturePainter {
        { [self] width, height, index, pts in
            let draws = lock.withLock { () -> Bool in
                calls.append([width, height, index])
                return !refused.contains(index)
            }
            guard draws else { return nil }
            return RawVideoFrame(
                width: width, height: height, ptsNanos: pts, rotation: .zero,
                pixels: SyntheticPixels(frameIndex: index))
        }
    }
}

/// 取到的帧，按先后。
private final class Frames: @unchecked Sendable {
    private let lock = NSLock()
    private var video: [VideoFrame] = []
    private var ended = false

    var all: [VideoFrame] { lock.withLock { video } }
    var count: Int { lock.withLock { video.count } }
    var isFinished: Bool { lock.withLock { ended } }

    func collect(_ stream: AsyncStream<MediaFrame>) {
        Task {
            for await frame in stream {
                if case .video(let frame) = frame { lock.withLock { video.append(frame) } }
            }
            lock.withLock { ended = true }
        }
    }
}

/// 车机两档屏区各自谈成的格式（帧率是亿连宿的上限 60；这个源自己封顶 30）。
private let car = NegotiatedFormat(width: 1904, height: 672, fps: 60, videoCodec: .h264, hasAudio: false)
private let wide = NegotiatedFormat(width: 2336, height: 816, fps: 60, videoCodec: .h264, hasAudio: false)
/// 每秒 30 帧时两帧之间隔多久。
private let frameInterval = TimeSpan(nanos: 1_000_000_000 / 30)

/// 调试用的测试画面源（`TestPictureSource`）：按运行环境的钟一帧一帧出，接收端要关键帧、要换尺寸都跟得上。
/// 画画的人和编码器在这里是替身；真的那两样在苹果平台上（`AppleAdapterTests.TestPictureTests`）。
final class TestPictureSourceTests: XCTestCase {
    private struct Rig {
        let clock = VirtualClock()
        let encoders = SyntheticVideoEncoderFactory()
        let notes = RecordingNotes()
        let log = PainterLog()
        let frames = Frames()
        let source: TestPictureSource
        var env: RuntimeEnv {
            RuntimeEnv(
                clock: clock, random: DeterministicRandom(), fabric: InMemoryFabric(),
                videoEncoders: encoders, notes: notes)
        }

        init() { source = TestPictureSource(painter: log.painter) }

        func start(_ format: NegotiatedFormat) async throws {
            frames.collect(try await source.start(prefer: format, env: env))
        }
    }

    /// 一起来就有第一帧（不等钟）：按接收端要的尺寸画、是关键帧。编码器按那个尺寸开，帧率封顶 30，基线档。
    func testTheFirstFrameComesAtOnceAtTheSizeTheReceiverAsksFor() async throws {
        let rig = Rig()
        try await rig.start(car)
        try await waitUntil("第一帧出来了") { rig.frames.count == 1 }
        XCTAssertEqual(rig.log.asked, [[1904, 672, 0]])
        XCTAssertEqual(rig.frames.all.first?.keyframe, true)
        let configuration = try unwrap(rig.encoders.encoders.first).configuration
        XCTAssertEqual([configuration.width, configuration.height, configuration.fps], [1904, 672, 30])
        XCTAssertEqual(configuration.h264Profile, .baseline)
        XCTAssertEqual(
            rig.notes.notes(about: "encoder.open").map { [$0["size"], $0["fps"]] }, [["1904x672", "30"]])
        await rig.source.stop()
    }

    /// 之后按钟走：到点出一帧，差 1 纳秒不出；一帧出完才挂下一帧的定时器，钟上最多挂着一个。
    func testFramesFollowTheClockOneAtATime() async throws {
        let rig = Rig()
        try await rig.start(car)
        try await waitUntil("第一帧出来、下一帧的定时器挂上了") {
            rig.frames.count == 1 && rig.clock.pendingDelays == [frameInterval]
        }
        rig.clock.advance(by: TimeSpan(nanos: frameInterval.nanos - 1))
        XCTAssertEqual(rig.clock.pendingDelays, [TimeSpan(nanos: 1)], "还差 1 纳秒")
        rig.clock.advance(by: TimeSpan(nanos: 1))
        try await waitUntil("第二帧出来、再下一帧的定时器挂上了") {
            rig.frames.count == 2 && rig.clock.pendingDelays == [frameInterval]
        }
        XCTAssertEqual(rig.log.asked.map { $0[2] }, [0, 1])
        XCTAssertEqual(rig.frames.all.last?.keyframe, false, "平常的帧不是关键帧")
        await rig.source.stop()
    }

    /// 接收端要关键帧：下一帧就是。
    func testAKeyframeRequestIsHonouredOnTheNextFrame() async throws {
        let rig = Rig()
        try await rig.start(car)
        try await waitUntil("第一帧") { rig.frames.count == 1 && rig.clock.pendingDelays == [frameInterval] }
        await rig.source.inject(.keyframeRequest)
        rig.clock.advance(by: frameInterval)
        try await waitUntil("第二帧") { rig.frames.count == 2 && rig.clock.pendingDelays == [frameInterval] }
        XCTAssertEqual(rig.frames.all.last?.keyframe, true)
        rig.clock.advance(by: frameInterval)
        try await waitUntil("第三帧") { rig.frames.count == 3 }
        XCTAssertEqual(rig.frames.all.last?.keyframe, false, "只那一帧")
        await rig.source.stop()
    }

    /// 接收端中途换了尺寸：从下一帧起按新尺寸画、换一个编码器编（原来那个收掉），那一帧是关键帧。
    func testANewSizeTakesEffectFromTheNextFrame() async throws {
        let rig = Rig()
        try await rig.start(car)
        try await waitUntil("第一帧") { rig.frames.count == 1 && rig.clock.pendingDelays == [frameInterval] }
        let accepted = await rig.source.reformat(to: wide)
        XCTAssertTrue(accepted)
        rig.clock.advance(by: frameInterval)
        try await waitUntil("换了尺寸之后的一帧") { rig.frames.count == 2 }
        XCTAssertEqual(rig.log.asked, [[1904, 672, 0], [2336, 816, 1]])
        XCTAssertEqual(rig.frames.all.last?.keyframe, true)
        let encoders = rig.encoders.encoders
        XCTAssertEqual(
            encoders.map { [$0.configuration.width, $0.configuration.height] }, [[1904, 672], [2336, 816]])
        XCTAssertTrue(encoders[0].isFinished, "原来那个编码器收掉了")
        await rig.source.stop()
    }

    /// 只出 H.264：别的编码换不了；没起来的时候也换不了。
    func testOnlyH264AndOnlyWhileRunning() async throws {
        let rig = Rig()
        let early = await rig.source.reformat(to: wide)
        XCTAssertFalse(early, "还没起来")
        try await rig.start(car)
        let other = NegotiatedFormat(width: 1904, height: 672, fps: 30, videoCodec: .h265, hasAudio: false)
        let refused = await rig.source.reformat(to: other)
        XCTAssertFalse(refused)
        await rig.source.stop()
    }

    /// 有一帧画不出来：那一帧不出，接着照常出；停的时候记一笔出了几帧、几帧没出来。流跟着结束，
    /// 钟上不留定时器。
    func testAFrameThatCannotBeDrawnIsSkippedAndTheSummarySaysSo() async throws {
        let rig = Rig()
        rig.log.refuse(1)
        try await rig.start(car)
        try await waitUntil("第一帧") { rig.frames.count == 1 && rig.clock.pendingDelays == [frameInterval] }
        rig.clock.advance(by: frameInterval)
        try await waitUntil("画不出来的那一帧过去了") {
            rig.log.asked.count == 2 && rig.clock.pendingDelays == [frameInterval]
        }
        XCTAssertEqual(rig.frames.count, 1)
        rig.clock.advance(by: frameInterval)
        try await waitUntil("下一帧照常") { rig.frames.count == 2 }

        await rig.source.stop()
        try await waitUntil("流结束了") { rig.frames.isFinished }
        XCTAssertEqual(rig.clock.pendingDelays, [])
        XCTAssertEqual(
            rig.notes.notes(about: "testpicture.summary").map { [$0["frames"], $0["notEncoded"]] },
            [["2", "1"]])
        XCTAssertTrue(try unwrap(rig.encoders.encoders.first).isFinished)
    }

    /// 运行环境里没有编码器：起不来，说得出是这个原因。同一个源不能起两次。
    func testItSaysSoWhenThereIsNoEncoderOrItIsAlreadyRunning() async throws {
        let rig = Rig()
        let bare = RuntimeEnv(clock: rig.clock, random: DeterministicRandom(), fabric: InMemoryFabric())
        do {
            _ = try await rig.source.start(prefer: car, env: bare)
            XCTFail("没有编码器不该起得来")
        } catch {
            XCTAssertEqual(error as? TestPictureSource.Failure, .noVideoEncoder)
        }
        try await rig.start(car)
        do {
            _ = try await rig.source.start(prefer: car, env: rig.env)
            XCTFail("不该起两次")
        } catch {
            XCTAssertEqual(error as? TestPictureSource.Failure, .alreadyStarted)
        }
        await rig.source.stop()
    }

    // MARK: 整条链路：控制器 → 编排器 → 亿连宿 → 虚拟车机

    /// 拿它当内容源投给亿连车机：车机收到的第一帧就是它要的尺寸的关键帧（过得了首帧校验），之后按钟一帧
    /// 一帧到；车机中途换了屏区尺寸，不用重来，接着收到新尺寸的关键帧。
    func testCastToACarItShowsPictureAndFollowsAResize() async throws {
        let world = World()
        let car = world.startCar()
        let log = PainterLog()
        let testPicture = SourceOption(id: TestPictureSource.sourceID) {
            TestPictureSource(painter: log.painter)
        }
        let controller = CastController(
            CastEnvironment(
                runtime: world.runtime, sinks: [world.sink], sources: [testPicture], store: world.store))
        await controller.startDiscovery()
        world.announceCar()
        try await waitUntil("车机出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
        let clock = world.clock
        let started = clock.scheduledCount
        await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
        try await waitUntil("第一帧到了车机") { await car.recorder.videoCount() >= 1 }
        XCTAssertEqual(log.asked.first, [1904, 672, 0])
        let rejected = await car.mirror.rejectedFrames
        XCTAssertEqual(rejected, 0, "首帧校验没有拒掉它")

        // 之后的帧按钟到：它每出一帧续挂一只「下一帧」的闹钟。先等头一只挂上，然后一帧一帧拨——每拨过一帧的
        // 间隔，等它把下一只挂上（那时这一帧已经画过、交出去了）再拨下一下。
        // （第一帧到了车机，控制器那一头可能还没轮到记下「出画面了」：等它记下，再读谈成的格式。）
        try await waitUntil("正在出画面") { isStreaming(await controller.snapshot) }
        guard case .streaming(let format)? = await controller.snapshot.session?.phase else {
            return XCTFail("该是正在出画面")
        }
        // （车机要的帧率比它出得了的高：它按自己的上限出。）
        let fps = min(format.fps, TestPictureSource.maxFPS)
        let frame = TimeSpan(nanos: 1_000_000_000 / Int64(fps))
        let ticking = await clock.newTimer(since: started, lasting: frame)
        XCTAssertTrue(ticking, "下一帧的闹钟挂上了")
        for _ in 0..<3 {
            let rearmed = await clock.advance(by: frame, thenAwaitTimer: frame)
            XCTAssertTrue(rearmed, "出了一帧，下一帧的闹钟接着挂上了")
        }
        try await waitUntil("之后的帧按钟到") { await car.recorder.videoCount() >= 4 }
        await car.reconfigure(width: 2348, height: 816)
        // 车机换了尺寸：要它换的那一声到了内容源、它答应了，快照里的格式才跟着变（那几步和钟无关，先等它们转完
        // ——不然钟拨得比它们转得快，出多少帧都还是老尺寸）。之后的下一帧就按新尺寸画：接着一帧一帧拨。
        try await waitUntil("内容源答应了换尺寸") {
            guard case .streaming(let now)? = await controller.snapshot.session?.phase else { return false }
            return now.width == 2336 && now.height == 816
        }
        for _ in 0..<fps where !log.asked.contains(where: { $0[0] == 2336 && $0[1] == 816 }) {
            let rearmed = await clock.advance(by: frame, thenAwaitTimer: frame)
            XCTAssertTrue(rearmed, "出了一帧，下一帧的闹钟接着挂上了")
        }
        try await waitUntil("新尺寸的画面到了车机") { log.asked.contains { $0[0] == 2336 && $0[1] == 816 } }
        let snapshot = await controller.snapshot
        XCTAssertEqual(snapshot.session?.reconnects, 0)
        XCTAssertNil(snapshot.lastFailure)
        XCTAssertEqual(world.notes.notes(about: "cast.start").count, 1, "没有重来")
        await controller.stopCasting()
    }
}
