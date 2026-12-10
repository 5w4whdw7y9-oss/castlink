import CastLinkCore
import CastLinkPorts
import EasyConnProtocol
import EasyConnSink
import Foundation
import Simulation
import XCTest

/// 整条亿连路径上「车机要的画面尺寸变了」的场景：真的亿连宿、编排器，脚本车机照真接收端的规矩来
/// （按应答的尺寸校验首帧，尺寸对不上的帧全部丢掉——真车上就是全程黑屏）。
///
/// 车机切换布局断开重连后可能请求另一档尺寸（如 1908×672 与 2348×816 互换）；不同屏幕尺寸也各异。
/// 要求：换了尺寸再连上，车机的首帧校验一帧都不丢，画面按次序解得出来，触控按新尺寸换算；
/// 内容源换不了格式的话，投屏当场以「协商失败」结束，什么都不留下。
///
/// 编排器这一层的同类场景（中途改、接连改、和喊停撞在一起）在 `FormatChangeScenarioTests`。
final class EasyConnFormatChangeScenarioTests: XCTestCase {
    private struct Cast {
        let world: FaultWorld
        let car: ScriptedEasyConnCar
        let running: RunningCast<ScriptedEasyConnCar>
    }

    /// - Parameter maxReconnects: 车机一条会话没站稳（10 秒）就又断，算连续失败；要连着换很多次尺寸的用例把它放大。
    private func startCast(width: Int, height: Int, maxReconnects: Int = 4) async throws -> Cast {
        let world = FaultWorld()
        let car = ScriptedEasyConnCar(fabric: world.wire, width: width, height: height)
        try car.start()
        // 这里的车机是断电（连接当场关掉），手机靠连接关闭得知，用不着判活；握手、判活的时限都给得很宽，
        // 机器再忙也不会因为它们到点而多出一次重连（这些时限走的是真实时间）。退避封顶 20 毫秒。
        let sink = EasyConnReverseSink(
            handshakeTimeoutNanos: 20_000_000_000, pullHoldNanos: 5_000_000,
            livenessTimeout: .seconds(30),
            inviteCooldown: .milliseconds(5))
        let running = try await FaultScenarios.startStreaming(
            world: world, receiver: car, sink: sink,
            peer: DiscoveredPeer(id: "car:10930", name: "scripted", sinkID: sink.id),
            maxReconnects: maxReconnects, maxBackoff: .milliseconds(20))
        return Cast(world: world, car: car, running: running)
    }

    /// 车机断电，换一套屏参再上电；等它按新尺寸连上并出画面。
    private func comeBack(_ cast: Cast, width: Int, height: Int, _ what: String) async throws {
        let car = cast.car
        let before = car.sessionCount
        car.setScreen(width: width, height: height)
        await car.powerOff()
        try await waitUntil("\(what)：车机按新屏参重连上") {
            car.sessionCount > before && car.latest?.stage == 5
        }
        try await waitUntil("\(what)：重连后车机照常出画面") { (car.latestFrames?.count ?? 0) >= 20 }
    }

    /// 这条会话：首帧校验一帧不丢，画面从关键帧开始、一帧不坏，内容源出的正是应答给车机的尺寸。
    private func assertPicture(
        _ cast: Cast, requested: (Int, Int), _ what: String, file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let session = try XCTUnwrap(cast.car.latest, file: file, line: line)
        XCTAssertEqual(
            session.rejectedFirstFrames, 0, "\(what)：有帧被车机的首帧尺寸校验丢掉了（源没按新尺寸出）", file: file, line: line)
        XCTAssertTrue(
            session.frames.firstIsKeyframe && session.frames.isClean, "\(what)：\(session.frames.summary)",
            file: file, line: line)
        let stream = EasyConnCapture.streamSize(requestedWidth: requested.0, requestedHeight: requested.1)
        XCTAssertEqual(
            [session.repliedWidth, session.repliedHeight], [stream.width, stream.height],
            "\(what)：应答给车机的尺寸", file: file, line: line)
        XCTAssertEqual(
            cast.running.source.negotiated.map { [$0.width, $0.height] }, [stream.width, stream.height],
            "\(what)：内容源出的尺寸", file: file, line: line)
    }

    /// 手指落在画面的四角和正中：传到内容源的位置差不出一个像素。
    private func assertTouchesLand(
        _ cast: Cast, _ what: String, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let source = cast.running.source
        let spots: [(Double, Double)] = [(0, 0), (1, 0), (0, 1), (1, 1), (0.5, 0.5)]
        for (fractionX, fractionY) in spots {
            let before = source.inputs.count
            let tapped = await cast.car.tap(fractionX: fractionX, fractionY: fractionY)
            let view = try XCTUnwrap(tapped, "\(what)：会话没协商完", file: file, line: line)
            // 这期间内容源还可能收到别的回注（要关键帧）：只数触控。
            let touchesSince: @Sendable () -> [TouchEvent] = {
                source.inputs.dropFirst(before).compactMap { event -> TouchEvent? in
                    if case .touch(let touch) = event { return touch } else { return nil }
                }
            }
            try await waitUntil("\(what)：点在 (\(fractionX), \(fractionY)) 的那一下传到内容源", file: file, line: line) {
                touchesSince().count >= 2
            }
            let touches = touchesSince()
            XCTAssertEqual(
                touches.map(\.phase), [.began, .ended], "\(what)：按下、抬起各一次", file: file, line: line)
            for touch in touches {
                // 手指在视图最右一列时比例是 (宽−1)/宽：允许差一个像素。
                XCTAssertEqual(
                    touch.point.x, min(fractionX, Double(view.width - 1) / Double(view.width)),
                    accuracy: 1.0 / Double(view.width),
                    "\(what)：(\(fractionX), \(fractionY)) 的横坐标", file: file, line: line)
                XCTAssertEqual(
                    touch.point.y, min(fractionY, Double(view.height - 1) / Double(view.height)),
                    accuracy: 1.0 / Double(view.height),
                    "\(what)：(\(fractionX), \(fractionY)) 的纵坐标", file: file, line: line)
            }
        }
    }

    private func finish(_ cast: Cast, _ what: String) async throws {
        try await FaultScenarios.stop(cast.running)
        await cast.car.shutdown()
        await cast.world.assertNothingLeftBehind(what)
    }

    /// 车机断电，再上电时是另一档布局（2348×816）：重连后首帧校验一帧不丢，画面照常走，触控按新尺寸换算。
    func testCarComingBackWithItsOtherLayoutGetsPictureAtThatSize() async throws {
        let cast = try await startCast(width: 1908, height: 672)
        let car = cast.car
        try await waitUntil("车机收到 20 帧") { (car.latestFrames?.count ?? 0) >= 20 }
        try assertPicture(cast, requested: (1908, 672), "第一档")
        try await assertTouchesLand(cast, "第一档")

        try await comeBack(cast, width: 2348, height: 816, "换到第二档")
        try assertPicture(cast, requested: (2348, 816), "第二档")
        try await assertTouchesLand(cast, "第二档")
        XCTAssertEqual(cast.running.source.startCount, 1, "内容源在原来的帧流上换尺寸，不重新启动")

        try await comeBack(cast, width: 1908, height: 672, "换回第一档")
        try assertPicture(cast, requested: (1908, 672), "回到第一档")
        try await assertTouchesLand(cast, "回到第一档")
        try await finish(cast, "两档布局来回换之后")
    }

    /// 十一个分辨率在一次投屏里轮流切换（每换一个，虚拟车机重连并请求新尺寸）：
    /// 每一个都要首帧不丢帧、画面一帧不坏、四角和正中的触控差不出一个像素。
    /// 头两个（1908×672、2348×816）在真接收端上验过，其余只有这里的仿真。
    func testElevenScreenSizesWorkOneAfterAnother() async throws {
        let sizes: [(String, Int, Int)] = [
            ("宽屏 A", 1908, 672), ("超宽屏", 2348, 816), ("宽屏 A 的兼容编码", 1904, 672),
            ("宽屏 B", 1848, 672), ("未命名", 1824, 592), ("未命名", 1840, 608), ("未命名", 1888, 656),
            ("未命名", 1840, 640), ("通用", 800, 448), ("通用", 1280, 720), ("通用", 1280, 480),
        ]
        let cast = try await startCast(width: sizes[0].1, height: sizes[0].2, maxReconnects: sizes.count + 1)
        let car = cast.car
        try await waitUntil("车机收到 20 帧") { (car.latestFrames?.count ?? 0) >= 20 }
        for (index, (name, width, height)) in sizes.enumerated() {
            let what = "\(name) \(width)×\(height)"
            if index > 0 { try await comeBack(cast, width: width, height: height, what) }
            try assertPicture(cast, requested: (width, height), what)
            try await assertTouchesLand(cast, what)
        }
        XCTAssertEqual(car.sessionCount, sizes.count, "每个尺寸一条会话，没有多余的重连")
        XCTAssertEqual(cast.running.source.startCount, 1)
        try await finish(cast, "十一个尺寸轮完之后")
    }

    /// 内容源中途换不了格式，车机换了一档再连：投屏当场以「协商失败」结束，监听口、连接、定时器什么都不留。
    func testASourceThatCannotReformatEndsTheCastCleanlyWhenTheCarComesBackAtAnotherSize() async throws {
        let cast = try await startCast(width: 1908, height: 672)
        let (car, running) = (cast.car, cast.running)
        try await waitUntil("车机收到 20 帧") { (car.latestFrames?.count ?? 0) >= 20 }
        running.source.refuseReformat()

        car.setScreen(width: 2348, height: 816)
        await car.powerOff()
        let run = running.run
        try await waitUntil("投屏自己结束", timeoutSeconds: 15) { run.isDone }
        guard case .negotiationFailed(let reason)? = run.error as? ProtocolError else {
            return XCTFail("应当以协商失败结束，实际是 \(String(describing: run.error))")
        }
        XCTAssertTrue(reason.contains("1904x672") && reason.contains("2336x816"), "原因里要写着新旧尺寸：\(reason)")
        XCTAssertEqual(running.source.stopCount, 1, "内容源要停掉")
        XCTAssertEqual(car.latest?.frames.count, 0, "按旧尺寸出的画面一帧都不该发给按新尺寸来的车机")
        XCTAssertEqual(car.latest?.rejectedFirstFrames, 0)
        XCTAssertEqual(running.world.clock.pendingTimers, 0, "结束时时间源上不该还挂着定时器")
        await car.shutdown()
        await cast.world.assertNothingLeftBehind("内容源换不了格式、投屏结束之后")
    }
}
