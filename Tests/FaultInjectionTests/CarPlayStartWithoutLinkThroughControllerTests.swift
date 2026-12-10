import BrowserReceiver
import CarPlayLoopback
import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

/// 点开始的那一刻手机没有网络，投给车机浏览器：从 App 的控制器走，真的车载界面接收端
/// （`CarPlayLoopbackSource`）和真的浏览器接收端（照组合根的配法，尺寸固定）。
///
/// 要看的两件事：
/// - 等网络不挡内容源：没有网络时车载界面的接收端已经听上了，手机的车载界面接得上来（真机上，网络正是靠
///   这个源让手机自己去连 Wi‑Fi 带起来的）；浏览器接收端等网络来了才开门。
/// - 没有记着的格式时按估的格式先起，对浏览器接收端估得准：网络来了之后接上去，不重起。
///
/// 「手机连上 Wi‑Fi、连通性监听报通」这一环是用例拨的；手机是脚本手机，该无网起投次序未在真机上单独复现。
final class CarPlayStartWithoutLinkThroughControllerTests: XCTestCase {
    private struct Rig {
        let world = FaultWorld()
        let controller: CastController
        let phone: ScriptedCarPlayPhone
        let viewers: ScriptedBrowserViewers

        init() {
            let identities = CarPlayIdentities()
            var configuration = BrowserHTTPListener.Configuration()
            configuration.additionalHosts = ["phone"]
            let sink = BrowserReceiverSink.http(
                port: 8080, bind: "phone", sizing: .fixed, configuration: configuration)
            let source = SourceOption(id: SourceID("carplay.loopback")) {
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
                manners: ScriptedCarPlayPhone.Manners(bareKeyframes: true, sendsAKeyframeWhenAsked: true))
            viewers = ScriptedBrowserViewers(fabric: world.wire)
        }

        func notes(_ topic: String) -> [DiagnosticNote] { world.notes.notes(about: topic) }
    }

    func testWithoutALinkTheInCarInterfaceStartsFirstAndJoinsTheBrowserReceiverOnceTheLinkIsUp() async throws
    {
        let rig = Rig()
        let controller = rig.controller
        rig.world.link.set(.down)

        await controller.startDiscovery()
        try await waitUntil("浏览器接收端出现在列表里") {
            await controller.snapshot.receivers.rows.contains { $0.peer.sinkID.raw == "browser.receiver" }
        }
        let rows = await controller.snapshot.receivers.rows
        await controller.cast(to: try XCTUnwrap(rows.first { $0.peer.sinkID.raw == "browser.receiver" }))

        // 没有网络：界面上在等网络，浏览器接收端没开门；车载界面的接收端已经按估的格式听上了。
        try await waitUntil("在等网络，车载界面的接收端先听上了") {
            guard case .waitingForLink? = await controller.snapshot.session?.phase else { return false }
            return rig.notes("carplay.receiver.listening").count == 1
        }
        let early = try XCTUnwrap(rig.notes("cast.source.early").first)
        XCTAssertEqual(
            [early["width"], early["height"], early["fps"], early["codec"], early["basis"]],
            ["1920", "1080", "60", "h264", "guess"])
        XCTAssertEqual(rig.notes("browser.receiver.listening").count, 0, "没有网络，浏览器接收端不开门")

        // 手机的车载界面这时就接得上来，问到的是估的那个尺寸；它出的画面还没有人收。
        let call = try await rig.phone.call(width: 1920, height: 1080)
        try await call.sendFrame()

        // 网络来了：浏览器接收端开门，谈成的正是估的那个格式——先起的那一个接上去，不重起。
        rig.world.link.set(.up)
        try await waitUntil("接收端连上，先起的内容源接上了") { rig.notes("cast.source.attach").count == 1 }
        let attach = try XCTUnwrap(rig.notes("cast.source.attach").first)
        XCTAssertEqual(attach["outcome"], "joined", "估的格式和浏览器接收端谈成的一样：\(attach.fields)")
        XCTAssertEqual(rig.notes("carplay.receiver.listening").count, 1, "没有重起")
        XCTAssertEqual(rig.phone.callCount, 1, "手机只来连了一回")

        // 观众打开接收页：拿到的第一帧是关键帧，之后照常。
        let viewer = try await rig.viewers.join(window: (1920, 1080))
        let browser = rig.viewers.browser(viewer)
        await browser.sendPing(t0: 1)
        try await waitUntil("接收端处理完观众的就绪") { await browser.pongCount >= 1 }
        let viewers = rig.viewers
        try await waitUntil("观众收到第一帧") { await viewers.frames(viewer).count >= 1 }
        try await call.sendFrame()
        try await waitUntil("观众收到下一帧") { await viewers.frames(viewer).count >= 2 }
        let frames = await rig.viewers.frames(viewer)
        XCTAssertTrue(frames.firstIsKeyframe && frames.isClean, "观众看到的 \(frames.summary)")
        try await waitUntil("界面显示在投") {
            if case .streaming? = await controller.snapshot.session?.phase { return true }
            return false
        }
        guard case .streaming(let format)? = await controller.snapshot.session?.phase else {
            return XCTFail("应当在投")
        }
        XCTAssertEqual(
            format, NegotiatedFormat(width: 1920, height: 1080, fps: 60, videoCodec: .h264, hasAudio: true))
        let failure = await controller.snapshot.lastFailure
        XCTAssertNil(failure)
        XCTAssertEqual(rig.notes("link.wait.timeout").count, 0)

        await controller.stopCasting()
        await controller.stopDiscovery()
        await rig.phone.shutdown()
        await rig.viewers.shutdown()
        await rig.world.assertNothingLeftBehind("没有网络时开始，投到浏览器接收端")
    }
}
