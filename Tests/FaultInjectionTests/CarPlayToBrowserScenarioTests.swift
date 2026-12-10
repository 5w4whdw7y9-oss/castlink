import BrowserReceiver
import CarPlayLoopback
import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

/// CarPlay 投到浏览器接收端的整条链路：脚本手机 → CarPlay 接收端（`CarPlayLoopbackSource`）→ 编排器 →
/// 浏览器接收端 → 车机浏览器（观众）。产品这一侧全是真的，两头是脚本。
///
/// 这条链路两头都会来来去去：观众随时加入、离开；手机挂断、重拨、锁屏。记录里没见过手机自己发关键帧（一部手机、32 遍投屏共 10.1 小时），
/// 帧很少的段见过（最少约每秒 0.07 帧，之后接着来的是增量帧；是否因画面不变是推的），整段不发又接着发没见过；开流时先单独发一份参数集、
/// 头一个关键帧不自带（89/89 读到；按个数推：后来的关键帧自己也不带，不是直接读到的）。脚本手机按不带参数集且静止时不发帧来测严补齐与追关键帧，所以要看住的是两条线交汇的地方：
/// - 观众加入时画面正好静止：他要的关键帧只能向手机要（经事件通道），手机出一个，他才有画面；
/// - 晚到的观众从关键帧看起，先到的观众一帧不丢；
/// - 观众拿到的每个关键帧都补齐了参数集——手机换了一通电话、参数集换了，补的也得是新的；
/// - 手机走了再回来、同一通里停了画面再起，观众不用刷新页面，接着从关键帧看；
/// - 观众点屏幕，手机收到，画面不受打扰。
///
/// 手机是脚本手机（`ScriptedCarPlayPhone`，照参考实现的次序连，码流按不带参数集且静止时不发帧的方式仿真），
/// 此具体故障组合未在真机上逐一复现。
final class CarPlayToBrowserScenarioTests: XCTestCase {
    private static let width = 1280
    private static let height = 720

    /// 浏览器接收端用的钟（微秒），用例自己拨。接收端手里留着最近一个关键帧和它之后的帧，关键帧到了之后
    /// 2 秒以内连上的观众从那一段接上、不向手机要（`BrowserJoinBacklog`）——「2 秒」是照这只钟算的。平时它
    /// 不走；要摆「画面已经静了好一会儿」就往前拨。
    private final class SinkClock: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Double = 1_000_000
        var now: Double { lock.withLock { value } }
        func advance(seconds: Double) { lock.withLock { value += seconds * 1_000_000 } }
    }

    private struct Rig {
        let world = FaultWorld()
        let source: CarPlayLoopbackSource
        let phone: ScriptedCarPlayPhone
        let viewers: ScriptedBrowserViewers
        let log = SessionLog()
        let sinkClock = SinkClock()
        let run: Outcome<Void>

        init() {
            let identities = CarPlayIdentities()
            let source = CarPlayLoopbackSource(
                accessoryID: identities.accessoryID, accessoryLTSK: identities.accessoryLTSK,
                accessoryLTPK: identities.accessoryLTPK,
                knownControllers: [identities.controllerID: identities.controllerLTPK])
            var configuration = BrowserHTTPListener.Configuration()
            configuration.additionalHosts = ["phone"]
            let sink = BrowserReceiverSink.http(
                port: 8080, bind: "phone",
                preferred: NegotiatedFormat(
                    width: CarPlayToBrowserScenarioTests.width, height: CarPlayToBrowserScenarioTests.height,
                    fps: 30, videoCodec: .h264, hasAudio: false),
                configuration: configuration, nowMicros: { [sinkClock] in sinkClock.now })
            let (log, env) = (self.log, world.env)
            let peer = DiscoveredPeer(id: "browser-receiver", name: "browser", sinkID: sink.id)
            self.source = source
            phone = ScriptedCarPlayPhone(fabric: world.wire, identities: identities, manners: .faithful)
            viewers = ScriptedBrowserViewers(fabric: world.wire)
            run = Outcome {
                try await SessionCoordinator().run(
                    source: source, sink: sink, peer: peer, env: env, maxReconnects: 0,
                    onEvent: { log.record($0) })
            }
        }

        /// 等到两头都能连了：浏览器接收端在听，CarPlay 接收端的几个口也在听。
        func ready() async throws {
            let (log, run) = (self.log, self.run)
            try await waitUntil("开始推流") { log.count("streaming") == 1 || run.isDone }
            if let error = run.error { throw error }
        }

        func call(
            width: Int = CarPlayToBrowserScenarioTests.width,
            height: Int = CarPlayToBrowserScenarioTests.height
        )
            async throws -> ScriptedCarPlayPhone.Call
        {
            try await phone.call(width: width, height: height)
        }

        /// 一位观众打开接收页，并等接收端把他的「就绪」处理完（同一位观众的消息按先后处理：他随后发的那个
        /// ping 有了回音，「就绪」就处理过了）。不等的话，「他加入」和「之后的画面」谁先谁后看调度：
        /// 接收端要是晚一步才认得他，前面那几帧他就收不到。
        func join(decoder: String = "webcodecs") async throws -> Int {
            let viewer = try await viewers.join(decoder: decoder)
            let browser = viewers.browser(viewer)
            await browser.sendPing(t0: 1)
            try await waitUntil("接收端处理完观众 \(viewer) 的就绪") { await browser.pongCount >= 1 }
            return viewer
        }

        /// 画面又静了这么久（浏览器接收端的钟往前拨）。过了 2 秒，接收端手里那一段就不给新来的观众了。
        func pictureStill(seconds: Double) { sinkClock.advance(seconds: seconds) }

        /// 这位观众按次序收到的帧号。
        func sequences(_ viewer: Int) async -> [Int] { await viewers.frames(viewer).sequences }

        /// 等这位观众收到的帧号正好是这些，并核对从头到尾解得出来（第一帧是带参数集的关键帧，增量帧都接得上）。
        func assertViewer(
            _ viewer: Int, sees expected: [Int], _ what: String, file: StaticString = #filePath,
            line: UInt = #line
        ) async throws {
            let viewers = self.viewers
            do {
                try await waitUntil("\(what)：观众 \(viewer) 收到 \(expected)", file: file, line: line) {
                    await viewers.frames(viewer).count >= expected.count
                }
            } catch {
                let reported = world.notes.notes(about: "carplay.receiver").map {
                    "\($0["event"] ?? "?")#\($0["call"] ?? "?")"
                }
                XCTFail(
                    "\(what)：观众 \(viewer) 到手的是 \(await sequences(viewer))；接收端报过：\(reported.suffix(12))",
                    file: file, line: line)
                throw error
            }
            let frames = await viewers.frames(viewer)
            XCTAssertEqual(frames.sequences, expected, what, file: file, line: line)
            XCTAssertTrue(
                frames.firstIsKeyframe && frames.isClean, "\(what)：观众 \(viewer) 看到的 \(frames.summary)",
                file: file, line: line)
        }

        /// 等几位观众各自至少收到这么多帧；等不到时把每位到手的帧号和接收端报过的事打出来。
        func waitForFrames(
            _ wanted: [(viewer: Int, count: Int)], _ what: String, file: StaticString = #filePath,
            line: UInt = #line
        ) async throws {
            let viewers = self.viewers
            do {
                try await waitUntil(what, file: file, line: line) {
                    for (viewer, count) in wanted where await viewers.frames(viewer).count < count {
                        return false
                    }
                    return true
                }
            } catch {
                var seen: [String] = []
                for (viewer, count) in wanted {
                    seen.append("观众 \(viewer) 要 \(count) 帧、到手 \(await sequences(viewer))")
                }
                let reported = world.notes.notes(about: "carplay.receiver").map {
                    "\($0["event"] ?? "?")#\($0["call"] ?? "?")"
                }
                XCTFail(
                    "\(what)：\(seen.joined(separator: "；"))；接收端报过：\(reported.suffix(12))", file: file,
                    line: line)
                throw error
            }
        }

        func finish(_ what: String, file: StaticString = #filePath, line: UInt = #line) async throws {
            run.cancel()
            await source.stop()
            let run = self.run
            try await waitForWindDown(run, "\(what)：喊停后收尾", file: file, line: line)
            await phone.shutdown()
            await viewers.shutdown()
            await world.assertNothingLeftBehind(what, file: file, line: line)
        }
    }

    // MARK: 观众加入时画面是静止的

    /// 手机在通话里、画面不动（一帧都不发）。这时观众打开接收页：他要的关键帧经事件通道到手机，手机出一个，
    /// 观众从它看起——关键帧到观众手里时带着参数集（手机发的那个不带）。之前没人在看的时候也一样。
    func testAViewerJoiningWhileThePictureIsStillGetsOneFromThePhone() async throws {
        let rig = Rig()
        try await rig.ready()
        let call = try await rig.call()
        XCTAssertEqual(call.framesSent, 0, "手机接通之后一帧还没发：画面是静止的")

        // 第一位观众：没有人发帧，他的画面只能来自他自己要的那个关键帧。
        let first = try await rig.join()
        try await rig.assertViewer(first, sees: [0], "第一位观众加入")
        XCTAssertGreaterThanOrEqual(call.keyframeRequests, 1, "观众要的关键帧到了手机")
        try await call.sendFrame()
        try await call.sendFrame()
        try await rig.assertViewer(first, sees: [0, 1, 2], "画面动起来之后")

        // 他走了，又没人在看了，画面也不动，一静就是好几秒（接收端手里留着的那一段过了 2 秒不给了）。
        // 再来一位：同样要得到关键帧。
        await rig.viewers.leave(first)
        rig.pictureStill(seconds: 3)
        let requestsBefore = call.keyframeRequests
        let sentBefore = call.framesSent
        let second = try await rig.join()
        try await rig.assertViewer(second, sees: [sentBefore], "没人在看的时候来的观众")
        XCTAssertGreaterThan(call.keyframeRequests, requestsBefore)
        try await call.sendFrame()
        try await rig.assertViewer(second, sees: [sentBefore, sentBefore + 1], "之后的画面接着来")

        XCTAssertEqual(rig.log.events, ["connecting(0)", "connected", "streaming"])
        try await rig.finish("画面静止时观众加入")
    }

    /// 第二位观众晚到（离上一个关键帧过了 2 秒）：他向手机要一个关键帧、从它看起；先到的那位一帧不丢、
    /// 一帧不坏（中间多出来的那个关键帧无妨）。
    func testALateViewerStartsFromAKeyframeAndTheFirstLosesNothing() async throws {
        let rig = Rig()
        try await rig.ready()
        let call = try await rig.call()
        let first = try await rig.join()
        try await rig.assertViewer(first, sees: [0], "先到的观众")
        try await call.sendFrame()
        try await call.sendFrame()
        try await rig.assertViewer(first, sees: [0, 1, 2], "先到的观众看了三帧")

        rig.pictureStill(seconds: 3)
        let late = try await rig.join()
        try await rig.assertViewer(late, sees: [3], "晚到的观众")
        try await call.sendFrame()
        try await call.sendFrame()
        try await rig.assertViewer(late, sees: [3, 4, 5], "晚到的观众接着看")
        try await rig.assertViewer(first, sees: [0, 1, 2, 3, 4, 5], "先到的观众一帧不丢")

        // 走 MSE 的也一样：晚到的要等到关键帧才有东西。
        rig.pictureStill(seconds: 3)
        let mse = try await rig.join(decoder: "mse")
        let browser = rig.viewers.browser(mse)
        try await waitUntil("走 MSE 的观众收到初始化段和一个关键帧片段") {
            let (segments, flags) = await (browser.fmp4InitSegments, browser.fmp4KeyFlags)
            return segments.count == 1 && flags == [true]
        }
        try await rig.assertViewer(first, sees: [0, 1, 2, 3, 4, 5, 6], "又多一个关键帧，先到的照样接得上")
        try await rig.finish("晚到的观众")
    }

    /// 真机上一遍的样子：三位观众在 1.3 秒里先后连上（+0、+179 毫秒、+1328 毫秒）。第一位要的
    /// 关键帧到了之后，后两位从接收端手里留着的那一段接上（最近一个关键帧和它之后的每一帧，2 秒以内）——
    /// 当场有画面，没有再向手机要。原来是三位各要一次，手机每被要一次就把编码器拆了重建，画面跟着糊三回。
    func testThreeViewersJoiningWithinTwoSecondsCostThePhoneOneKeyframe() async throws {
        let rig = Rig()
        try await rig.ready()
        let call = try await rig.call()
        let first = try await rig.join()
        try await rig.assertViewer(first, sees: [0], "第一位：他要来的那个关键帧")
        let asked = call.keyframeRequests

        rig.pictureStill(seconds: 0.179)
        let second = try await rig.join()
        try await rig.assertViewer(second, sees: [0], "第二位：从留着的那一幅接上")
        try await call.sendFrame()
        try await rig.assertViewer(first, sees: [0, 1], "画面动了一帧")

        rig.pictureStill(seconds: 1.149)
        let third = try await rig.join()
        try await rig.assertViewer(third, sees: [0, 1], "第三位：留着的那个关键帧和它之后的一帧")
        try await call.sendFrame()
        for viewer in [first, second, third] {
            try await rig.assertViewer(viewer, sees: [0, 1, 2], "三位都接着看，一帧不缺、不重")
        }

        // 浏览器这一头：只为第一位要过；后两位各记一笔「从留着的那一段接上」。
        let notes = rig.world.notes
        XCTAssertEqual(
            notes.notes(about: "browser.keyframe.asked").map { "\($0["viewer"] ?? "?") \($0["why"] ?? "?")" },
            ["1 join"])
        XCTAssertEqual(
            notes.notes(about: "browser.keyframe.reused").map {
                "\($0["viewer"] ?? "?") \($0["frames"] ?? "?") \($0["ageMs"] ?? "?")"
            }, ["2 1 179", "3 2 1328"])
        XCTAssertEqual(call.keyframeRequests, asked, "后两位没有让手机多收到关键帧请求")
        try await rig.finish("三位观众两秒内先后连上")
    }

    // MARK: 手机来来去去

    /// 手机挂断、过一会儿再打来（换了一通电话，参数集也换了）：观众的连接不断、不用刷新，新的一通一出画面
    /// 就接着看——从关键帧起，补在关键帧前面的是新一通的参数集。这期间加入的观众，等手机回来也有画面。
    ///
    /// 第二通用另一个画面尺寸，只为了分得出两套参数集（真手机按接收端报的尺寸出图，前后两通尺寸相同）。
    func testThePhoneHangingUpAndCallingBackKeepsTheViewersWatching() async throws {
        let rig = Rig()
        try await rig.ready()
        let firstCall = try await rig.call()
        let viewer = try await rig.join()
        try await rig.assertViewer(viewer, sees: [0], "第一通")
        try await firstCall.sendFrame()
        try await rig.assertViewer(viewer, sees: [0, 1], "第一通")

        await firstCall.hangUp()
        // 过了一会儿（上一通最后那个关键帧已经是 2 秒以前的事，接收端手里那一段不给了）才来一位。
        rig.pictureStill(seconds: 3)
        let waitingViewer = try await rig.join()
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(rig.run.isDone, "手机走了，投屏不结束")
        let closed = await rig.viewers.isClosed(viewer)
        XCTAssertFalse(closed, "观众的连接不该被关")
        let nothingYet = await rig.sequences(waitingViewer)
        XCTAssertEqual(nothingYet, [], "手机不在，新来的观众还没有画面")

        let secondCall = try await rig.call(width: 1024, height: 576)
        try await secondCall.sendFrame()
        try await secondCall.sendFrame()
        // 新一通的帧号从 0 重新数；它的第一帧是关键帧。（观众要过的关键帧可能让手机多出一个，所以只看开头两帧。）
        try await rig.waitForFrames([(viewer, 4), (waitingViewer, 2)], "手机回来之后两位观众都有新画面")
        let old = await rig.viewers.frames(viewer)
        XCTAssertEqual(Array(old.sequences.prefix(4)), [0, 1, 0, 1])
        XCTAssertTrue(old.isClean, "原来的观众：\(old.summary)")
        let new = await rig.viewers.frames(waitingViewer)
        XCTAssertEqual(Array(new.sequences.prefix(2)), [0, 1])
        XCTAssertTrue(new.firstIsKeyframe && new.isClean, "手机不在时来的观众：\(new.summary)")

        let oldSizes = await rig.viewers.pictureSizes(viewer)
        XCTAssertEqual(oldSizes, ["1280x720", "1024x576"], "关键帧前面补的参数集跟着换成了新一通的")
        let newSizes = await rig.viewers.pictureSizes(waitingViewer)
        XCTAssertEqual(newSizes, ["1024x576"], "新观众没有拿到上一通的参数集")

        XCTAssertEqual(rig.log.events, ["connecting(0)", "connected", "streaming"], "浏览器这一头没有重连")
        try await rig.finish("手机挂断再打来")
    }

    /// 同一通电话里手机停了画面又重新起（锁屏、解锁）：观众接着看，从关键帧起；这期间来的观众也一样。
    func testThePhoneStoppingAndRestartingTheVideoKeepsTheViewersWatching() async throws {
        let rig = Rig()
        try await rig.ready()
        let call = try await rig.call()
        let viewer = try await rig.join()
        try await rig.assertViewer(viewer, sees: [0], "锁屏之前")
        try await call.sendFrame()
        try await rig.assertViewer(viewer, sees: [0, 1], "锁屏之前")

        try await rig.phone.stopVideo(call)
        // 锁屏了一会儿（离上一个关键帧过了 2 秒）来一位观众：他要的关键帧经事件通道（还连着）到了手机，
        // 手机这会儿没有画面那一路可发，先欠着。
        rig.pictureStill(seconds: 3)
        let requestsBefore = call.keyframeRequests
        let duringLock = try await rig.join()
        try await waitUntil("锁屏期间来的观众要的关键帧到了手机") { call.keyframeRequests > requestsBefore }
        try await rig.phone.startVideoAgain(call, streamID: 4242)
        try await call.sendFrame()
        try await call.sendFrame()
        try await rig.waitForFrames([(viewer, 4), (duringLock, 2)], "解锁之后两位观众都有新画面")
        let old = await rig.viewers.frames(viewer)
        XCTAssertEqual(Array(old.sequences.prefix(4)), [0, 1, 2, 3], "帧号接着走")
        XCTAssertTrue(old.isClean, "原来的观众：\(old.summary)")
        XCTAssertEqual(Array(old.keyflags.prefix(3)), [true, false, true], "重新起的第一帧是关键帧")
        let new = await rig.viewers.frames(duringLock)
        XCTAssertEqual(Array(new.sequences.prefix(2)), [2, 3])
        XCTAssertTrue(new.firstIsKeyframe && new.isClean, "锁屏期间来的观众：\(new.summary)")
        try await rig.finish("锁屏再解锁")
    }

    // MARK: 观众点屏幕

    /// 观众在车机屏上点一下：按下、抬起各一份报告到手机，位置按手机画面的尺寸换算；画面照常，
    /// 点屏幕不引出关键帧请求。
    func testAViewersTouchReachesThePhoneWithoutDisturbingThePicture() async throws {
        let rig = Rig()
        try await rig.ready()
        let call = try await rig.call()
        let viewer = try await rig.join()
        try await rig.assertViewer(viewer, sees: [0], "点之前")
        let requestsBefore = call.keyframeRequests

        await rig.viewers.browser(viewer).sendTouch(id: 1, x: 0.25, y: 0.5)
        await rig.viewers.browser(viewer).sendTouchRelease()
        try await waitUntil("按下、抬起都到了手机") { call.touchReports.count == 2 }
        let down = [UInt8](call.touchReports[0])
        XCTAssertEqual(down.count, 12, "一份报告带全两指状态")
        XCTAssertEqual(Array(down[0...1]), [0, 1], "第一指按下")
        XCTAssertEqual(Int(down[2]) | Int(down[3]) << 8, 320, "横坐标 0.25 × 1280")
        XCTAssertEqual(Int(down[4]) | Int(down[5]) << 8, 360, "纵坐标 0.5 × 720")
        XCTAssertEqual([UInt8](call.touchReports[1])[1], 0, "第一指抬起")

        try await call.sendFrame()
        try await call.sendFrame()
        try await rig.assertViewer(viewer, sees: [0, 1, 2], "点了之后画面照常")
        XCTAssertEqual(call.keyframeRequests, requestsBefore, "点屏幕不引出关键帧请求")
        try await rig.finish("观众点屏幕")
    }
}
