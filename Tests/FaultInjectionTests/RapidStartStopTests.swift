import BrowserReceiver
import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import EasyConnSink
import Foundation
import Simulation
import XCTest

/// 重连竞态里「人」这一头：快速连点开始 / 停止、不等停完就再投、几处同时点。
/// 走真控制器、真的宿，对端是脚本车机 / 脚本观众，产品一侧的连接全部经过故障装饰器好做清点。
///
/// 要求：不挂住、不崩；折腾完之后什么都不剩（监听口、连接、定时器、内容源对象）；最后再投一次照常出画面。
/// 不要求折腾过程中每一次投屏都成功——上一次还没拆完就再投会撞端口，那是控制器的事，另有用例。
final class RapidStartStopTests: XCTestCase {
    private final class Sources: @unchecked Sendable {
        private let lock = NSLock()
        private var made: [ScriptedSource] = []
        let released = ReleaseWatch()

        func make() -> ScriptedSource {
            let source = ScriptedSource()
            lock.withLock {
                made.append(source)
                released.watch(source, "第 \(made.count) 个内容源")
            }
            return source
        }

        var count: Int { lock.withLock { made.count } }
        var latest: ScriptedSource? { lock.withLock { made.last } }
        /// 放掉对内容源的引用，好核对别处是不是还攥着它们。
        func forget() { lock.withLock { made.removeAll() } }
    }

    private struct Rig {
        let world = FaultWorld()
        let sources = Sources()
        let controller: CastController
        let sinkID: SinkID
        let host: String
        let port: Int

        init(sink: any ProjectionSink, host: String, port: Int) {
            let sources = self.sources
            controller = CastController(
                CastEnvironment(
                    runtime: world.env, sinks: [sink],
                    sources: [SourceOption(id: SourceID("scripted")) { sources.make() }],
                    store: InMemoryKeyValueStore(),
                    reconnect: ReconnectPolicy(
                        maxReconnects: 2, backoff: .milliseconds(5), maxBackoff: .milliseconds(20))))
            sinkID = sink.id
            self.host = host
            self.port = port
        }

        func cast() async throws {
            try await controller.cast(toHost: host, port: port, via: sinkID)
        }

        func isStreaming() async -> Bool {
            if case .streaming? = await controller.snapshot.session?.phase { return true }
            return false
        }

        /// `stopCasting()` 限时返回。
        func stop(_ what: String, file: StaticString = #filePath, line: UInt = #line) async throws {
            let controller = self.controller
            let stopping = Outcome { await controller.stopCasting() }
            try await waitUntil("\(what)：stopCasting 应限时返回", timeoutSeconds: 10, file: file, line: line) {
                stopping.isDone
            }
        }

        /// 折腾完之后：什么都不剩，内容源对象都放掉了。
        func assertQuiet(_ what: String, file: StaticString = #filePath, line: UInt = #line) async {
            await world.assertNothingLeftBehind(what, file: file, line: line)
            sources.forget()
            await sources.released.assertAllReleased(what, seconds: 5, file: file, line: line)
        }
    }

    // MARK: 亿连

    private func easyConnRig() throws -> (Rig, ScriptedEasyConnCar) {
        // 握手时限给 3 秒（时间是真的，这里的握手是该成的，不压）。
        let sink = EasyConnReverseSink(
            handshakeTimeoutNanos: 3_000_000_000, pullHoldNanos: 5_000_000,
            livenessTimeout: .milliseconds(400), inviteCooldown: .milliseconds(5))
        let rig = Rig(sink: sink, host: "car", port: 10930)
        let car = ScriptedEasyConnCar(fabric: rig.world.wire)
        try car.start()
        return (rig, car)
    }

    /// 最后再投一次：出画面，车机收到的从关键帧开始、一帧不坏。
    private func assertAFinalCastStreams(
        _ rig: Rig, _ car: ScriptedEasyConnCar, _ what: String, file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let before = car.sessionCount
        try await rig.cast()
        try await waitUntil("\(what)：最后一次投屏出画面", timeoutSeconds: 10, file: file, line: line) {
            await rig.isStreaming()
        }
        rig.sources.latest?.startTicking()
        try await FaultScenarios.assertPictureRecovers(
            car, afterSessions: before, what, file: file, line: line)
        try await rig.stop(what, file: file, line: line)
    }

    /// 开始、停止、开始、停止……80 轮，间隔从 0 到 15 毫秒随机：停在握手的各个位置上。
    func testHammeringStartAndStopOnTheSameCar() async throws {
        let (rig, car) = try easyConnRig()
        for round in 0..<80 {
            try await rig.cast()
            try await Task.sleep(nanoseconds: UInt64.random(in: 0...15_000_000))
            try await rig.stop("第 \(round) 轮")
        }
        XCTAssertEqual(rig.sources.count, 80, "每次投屏各用一个新的内容源")
        await rig.world.assertNothingLeftBehind("连点 80 轮开始 / 停止之后")
        try await assertAFinalCastStreams(rig, car, "连点之后")
        await car.shutdown()
        await rig.assertQuiet("连点 80 轮、再完整投一次之后")
    }

    /// 不点停止，直接一次接一次地投同一台车（控制器自己先停掉上一次）。
    func testCastingAgainAndAgainWithoutStoppingFirst() async throws {
        let (rig, car) = try easyConnRig()
        for _ in 0..<40 {
            try await rig.cast()
            try await Task.sleep(nanoseconds: UInt64.random(in: 0...20_000_000))
        }
        try await rig.stop("连投 40 次之后")
        await rig.world.assertNothingLeftBehind("连投 40 次之后")
        try await assertAFinalCastStreams(rig, car, "连投之后")
        await car.shutdown()
        await rig.assertQuiet("连投 40 次、再完整投一次之后")
    }

    /// 几处同时点：12 个任务各自随机地投、停，交错在一起。
    func testStartAndStopTappedFromManyPlacesAtOnce() async throws {
        let (rig, car) = try easyConnRig()
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<12 {
                group.addTask {
                    for _ in 0..<6 {
                        if Bool.random() {
                            try? await rig.cast()
                        } else {
                            await rig.controller.stopCasting()
                        }
                        try? await Task.sleep(nanoseconds: UInt64.random(in: 0...8_000_000))
                    }
                }
            }
        }
        try await rig.stop("同时乱点之后")
        // 乱点的时候，上一次停止可能还在收尾、下一次投屏已经开始；等它们都落定。
        await rig.world.assertNothingLeftBehind("同时乱点之后")
        try await assertAFinalCastStreams(rig, car, "同时乱点之后")
        await car.shutdown()
        await rig.assertQuiet("同时乱点、再完整投一次之后")
    }

    // MARK: 浏览器

    /// 投到车机浏览器：开始、停止 60 轮，同一个端口反复监听、放掉；最后一次有观众进来能看到画面。
    func testHammeringStartAndStopOnTheBrowserReceiver() async throws {
        var configuration = BrowserHTTPListener.Configuration()
        configuration.additionalHosts = ["phone"]
        let sink = BrowserReceiverSink.http(
            port: 8080, bind: "phone",
            preferred: NegotiatedFormat(
                width: 1280, height: 720, fps: 30, videoCodec: .h264, hasAudio: false),
            configuration: configuration)
        let rig = Rig(sink: sink, host: "browser", port: 1)
        for round in 0..<60 {
            try await rig.cast()
            try await Task.sleep(nanoseconds: UInt64.random(in: 0...10_000_000))
            try await rig.stop("第 \(round) 轮")
        }
        await rig.world.assertNothingLeftBehind("浏览器接收端连点 60 轮之后")

        try await rig.cast()
        try await waitUntil("最后一次投屏开始发送", timeoutSeconds: 10) { await rig.isStreaming() }
        rig.sources.latest?.startTicking()
        let viewers = ScriptedBrowserViewers(fabric: rig.world.wire)
        let viewer = try await viewers.join()
        try await waitUntil("观众收到 20 帧", timeoutSeconds: 10) { await viewers.frames(viewer).count >= 20 }
        let frames = await viewers.frames(viewer)
        XCTAssertTrue(frames.firstIsKeyframe && frames.isClean, "观众看到的：\(frames.summary)")
        try await rig.stop("最后一次")
        await viewers.shutdown()
        await rig.assertQuiet("浏览器接收端连点之后")
    }
}
