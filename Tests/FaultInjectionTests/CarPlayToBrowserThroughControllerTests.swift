import BrowserReceiver
import CarPlayLoopback
import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

/// 车载界面投到本机的浏览器接收端，从 App 的控制器走：`CastController.cast(to:)` → 设置的收紧层 → 编排器 →
/// CarPlay 接收端（`CarPlayLoopbackSource`）与浏览器接收端 → 观众。`CarPlayToBrowserScenarioTests` 看的是
/// 编排器以下的那一段；这里多出来的是控制器这一层：谈成的格式（设置的帧率上限、接收端要的尺寸）、界面上的
/// 状态、观众报的窗口大小怎么处置。
///
/// 浏览器接收端在组合根里配的是固定尺寸（`App/CastLinkApp/LiveEnvironment.swift`）；带调试参数时配成
/// 跟屏出流（按该听的那位观众窗口屏幕像素经规整后出流；车载界面内容源中途无法变更尺寸，换尺寸需整条重来）。
/// 两种配法各一条用例。
///
/// 本用例采用脚本手机仿真控制器与浏览器接收端联调，具体组合未在真机上逐一复现。
final class CarPlayToBrowserThroughControllerTests: XCTestCase {
    private static let sourceID = SourceID("carplay.loopback")

    private struct Rig {
        let world = FaultWorld()
        let controller: CastController
        let phone: ScriptedCarPlayPhone
        let viewers: ScriptedBrowserViewers

        /// - Parameter phoneAnswersKeyframeRequests: 接收端要关键帧时手机马上出一个（真手机这样）。给 false 是
        ///   一部连上了却一直不出图的手机：画面口连上、参数集到了，要它出关键帧它也不出。
        init(sizing: BrowserSizing, phoneAnswersKeyframeRequests: Bool = true) {
            let identities = CarPlayIdentities()
            var configuration = BrowserHTTPListener.Configuration()
            configuration.additionalHosts = ["phone"]
            let sink = BrowserReceiverSink.http(
                port: 8080, bind: "phone", sizing: sizing, configuration: configuration)
            let source = SourceOption(id: CarPlayToBrowserThroughControllerTests.sourceID) {
                CarPlayLoopbackSource(
                    accessoryID: identities.accessoryID, accessoryLTSK: identities.accessoryLTSK,
                    accessoryLTPK: identities.accessoryLTPK,
                    knownControllers: [identities.controllerID: identities.controllerLTPK])
            }
            controller = CastController(
                CastEnvironment(
                    runtime: world.env, sinks: [sink], sources: [source], store: InMemoryKeyValueStore()))
            phone = ScriptedCarPlayPhone(
                fabric: world.wire, identities: identities,
                manners: ScriptedCarPlayPhone.Manners(
                    bareKeyframes: true, sendsAKeyframeWhenAsked: phoneAnswersKeyframeRequests))
            viewers = ScriptedBrowserViewers(fabric: world.wire)
        }

        /// 找到浏览器接收端那一行，点它，等界面显示在投。返回谈成的格式。
        func cast() async throws -> NegotiatedFormat {
            await controller.startDiscovery()
            let controller = self.controller
            try await waitUntil("浏览器接收端出现在列表里") {
                await controller.snapshot.receivers.rows.contains { $0.peer.sinkID.raw == "browser.receiver" }
            }
            let rows = await controller.snapshot.receivers.rows
            await controller.cast(to: try XCTUnwrap(rows.first { $0.peer.sinkID.raw == "browser.receiver" }))
            return try await waitUntilWaitingForThePhone()
        }

        /// 等到「接收端开好了、内容源起来了（这一次投屏的车载界面接收端听上了）、还没有画面」：界面上是
        /// 「等第一帧」。返回谈成的格式。
        func waitUntilWaitingForThePhone(file: StaticString = #filePath, line: UInt = #line) async throws
            -> NegotiatedFormat
        {
            let (controller, notes) = (self.controller, world.notes)
            try await waitUntil("接收端开好、车载界面的接收端听上，等手机", file: file, line: line) {
                let snapshot = await controller.snapshot
                if snapshot.lastFailure != nil { return true }
                guard case .starting? = snapshot.session?.phase else { return false }
                return notes.notes(about: "carplay.receiver.listening").count
                    == notes.notes(about: "cast.start").count
            }
            let snapshot = await controller.snapshot
            guard case .starting(let format)? = snapshot.session?.phase else {
                throw WaitTimeout(
                    description: "没投起来：\(String(describing: snapshot.lastFailure))，"
                        + "阶段 \(String(describing: snapshot.session?.phase))")
            }
            return format
        }

        /// 一位观众打开接收页（带着他的窗口大小），并等接收端把他的「就绪」处理完。
        func join(window: (width: Int, height: Int)) async throws -> Int {
            let viewer = try await viewers.join(window: window)
            let browser = viewers.browser(viewer)
            await browser.sendPing(t0: 1)
            try await waitUntil("接收端处理完观众 \(viewer) 的就绪") { await browser.pongCount >= 1 }
            return viewer
        }

        func waitForFrames(_ viewer: Int, _ count: Int, _ what: String) async throws {
            let viewers = self.viewers
            try await waitUntil("\(what)：观众 \(viewer) 收到 \(count) 帧") {
                await viewers.frames(viewer).count >= count
            }
        }

        func finish(_ what: String) async {
            await controller.stopCasting()
            await controller.stopDiscovery()
            await phone.shutdown()
            await viewers.shutdown()
            await world.assertNothingLeftBehind(what)
        }
    }

    /// 尺寸固定：谈成的是接收端要的 1080p、设置的 60 帧；观众的窗口比画面小、中途又变，画面尺寸不动，
    /// 投屏照常继续，他点屏幕手机照样收到。
    func testTheInCarInterfaceReachesTheBrowserAndAWindowOfAnotherSizeChangesNothing() async throws {
        let rig = Rig(sizing: .fixed)
        let format = try await rig.cast()
        XCTAssertEqual(format.width, 1920)
        XCTAssertEqual(format.height, 1080)
        XCTAssertEqual(format.fps, 60, "帧率上限默认 60，接收端也要 60")
        XCTAssertEqual(format.videoCodec, .h264)
        let session = await rig.controller.snapshot.session
        XCTAssertEqual(session?.source, Self.sourceID)

        let call = try await rig.phone.call(width: format.width, height: format.height)
        let viewer = try await rig.join(window: (1280, 720))
        try await rig.waitForFrames(viewer, 1, "观众加入")
        XCTAssertGreaterThanOrEqual(call.keyframeRequests, 1, "画面静止时加入的观众：他要的关键帧到了手机")
        try await call.sendFrame()
        try await call.sendFrame()
        try await rig.waitForFrames(viewer, 3, "画面动起来")
        let controller = rig.controller
        try await waitUntil("第一帧画面到手，界面显示在投") {
            if case .streaming? = await controller.snapshot.session?.phase { return true }
            return false
        }

        await rig.viewers.resize(viewer, width: 800, height: 480)
        try await call.sendFrame()
        try await rig.waitForFrames(viewer, 4, "窗口变小之后")
        let frames = await rig.viewers.frames(viewer)
        XCTAssertEqual(frames.sequences, [0, 1, 2, 3])
        XCTAssertTrue(frames.firstIsKeyframe && frames.isClean, "观众看到的 \(frames.summary)")
        let sizes = await rig.viewers.pictureSizes(viewer)
        XCTAssertEqual(sizes, ["1920x1080"], "画面尺寸从头到尾是谈成的那个")

        let after = await rig.controller.snapshot
        guard case .streaming(let still)? = after.session?.phase else {
            return XCTFail("窗口变了之后应当还在投，实际是 \(String(describing: after.session?.phase))")
        }
        XCTAssertEqual(still, format, "格式没有变")
        XCTAssertNil(after.lastFailure)
        await rig.controller.refreshThroughput()
        let sent = await rig.controller.snapshot.session?.throughput.totalFrames ?? 0
        XCTAssertGreaterThanOrEqual(sent, 4, "发送情况里数得到这几帧")
        await rig.finish("车载界面投到浏览器接收端")
    }

    /// 跟屏出流模式：观众窗口与当前画面尺寸不一致时，接收端上报其屏幕像素，
    /// 车载界面的源中途换不了尺寸——控制器替它重新开始**一次**，新的会话从观众要的像素起步。接收页被告知的
    /// 是「正在调整」而不是停止；它连回来报同样的窗口，不再重来，画面就是窗口那么大。
    ///
    /// 以前接收端不能从指定的像素起步：每条新会话又从 1080p 谈起、观众一连上又要换，重来三次这次投屏就以
    /// 「画面格式谈不拢」结束，所以组合根里只能配成固定尺寸（这条用例原来钉的就是那个）。「连着三次没出过
    /// 画面就不再试」的规矩还在，由 `CastControllerFormatTests` 拿假的接收端守着。
    func testFollowingTheViewersScreenRestartsOnceAndTheNewSessionStartsAtItsSize() async throws {
        let rig = Rig(sizing: .followsLeadViewer())
        let first = try await rig.cast()
        XCTAssertEqual([first.width, first.height], [1920, 1080])
        let (controller, notes) = (rig.controller, rig.world.notes)

        // 观众打开接收页，窗口 1280×720：接收端当场报上去，控制器重新开始。
        let viewer = try await rig.viewers.join(window: (1280, 720), named: "car")
        try await waitUntil("为换尺寸重新开始") { notes.notes(about: "cast.start").count == 2 }
        let page = rig.viewers.browser(viewer)
        try await waitUntil("接收页被告知") { await page.endCode != nil }
        let farewell = await page.endCode
        XCTAssertEqual(farewell, "resizing", "不是收场：接收页说「正在调整」，自己连回来")

        // 重新开始的那一趟从 1280×720 谈起；手机按它接上来，接收页连回来报同样的窗口。
        let second = try await rig.waitUntilWaitingForThePhone()
        XCTAssertEqual([second.width, second.height], [1280, 720], "新会话从观众要的像素起步")
        let call = try await rig.phone.call(width: second.width, height: second.height)
        let back = try await rig.viewers.join(window: (1280, 720), named: "car")
        try await rig.waitForFrames(back, 1, "连回来的接收页")
        try await call.sendFrame()
        try await rig.waitForFrames(back, 2, "画面在走")
        let sizes = await rig.viewers.pictureSizes(back)
        XCTAssertEqual(sizes, ["1280x720"], "画面就是窗口那么大")
        try await waitUntil("界面显示在投") {
            if case .streaming? = await controller.snapshot.session?.phase { return true }
            return false
        }
        let now = await controller.snapshot
        XCTAssertNil(now.lastFailure)
        XCTAssertEqual(notes.notes(about: "cast.start").map { $0["by"] }, ["user", "format"], "只重来一次")
        XCTAssertEqual(
            notes.notes(about: "browser.sizing.asked").map { $0["pixels"] }, ["1280x720"], "同一个窗口不再报")
        await call.hangUp()
        await rig.finish("跟着看的那块屏出流")
    }
}
