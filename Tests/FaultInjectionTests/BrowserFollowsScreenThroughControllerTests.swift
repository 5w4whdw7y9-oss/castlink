import BrowserReceiver
import CarPlayLoopback
import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

/// 车机浏览器跟屏出流（按该听的那位观众窗口屏幕像素经规整后出流）的控制器端到端测试，验证两半衔接处：
/// 浏览器接收端报观众的屏幕像素（`BrowserSizing.followsLeadViewer`）→ 控制器认成手机画得了的像素 → 认下的和
/// 现在不一样就对同一台接收端重新开始一次、从认下的像素起步 → 观众连回来报同一个窗口不再重来 → 下一次投屏
/// 直接从记着的像素起步。主线（窗口正好是手机画得了的像素）在 `CarPlayToBrowserThroughControllerTests` 里；
/// 这里是控制器那一半管的：要挪的窗口、画不了的窗口、配了「屏幕 DPI」的接收端、记着的像素。
///
/// 车载界面的接收端、浏览器接收端都是真的那份代码；手机是脚本手机，观众是脚本浏览器，跟屏重协商路径未在真 iPhone 与真浏览器上逐一复现。
final class BrowserFollowsScreenThroughControllerTests: XCTestCase {
    private static let sourceID = SourceID("carplay.loopback")

    private struct Rig {
        let world = FaultWorld()
        let controller: CastController
        let phone: ScriptedCarPlayPhone
        let viewers: ScriptedBrowserViewers
        let store = InMemoryKeyValueStore()

        init() {
            let identities = CarPlayIdentities()
            var configuration = BrowserHTTPListener.Configuration()
            configuration.additionalHosts = ["phone"]
            let sink = BrowserReceiverSink.http(
                port: 8080, bind: "phone", sizing: .followsLeadViewer(), configuration: configuration)
            let source = SourceOption(id: BrowserFollowsScreenThroughControllerTests.sourceID) {
                CarPlayLoopbackSource(
                    accessoryID: identities.accessoryID, accessoryLTSK: identities.accessoryLTSK,
                    accessoryLTPK: identities.accessoryLTPK,
                    knownControllers: [identities.controllerID: identities.controllerLTPK])
            }
            controller = CastController(
                CastEnvironment(runtime: world.env, sinks: [sink], sources: [source], store: store))
            phone = ScriptedCarPlayPhone(
                fabric: world.wire, identities: identities,
                manners: ScriptedCarPlayPhone.Manners(bareKeyframes: true, sendsAKeyframeWhenAsked: true))
            viewers = ScriptedBrowserViewers(fabric: world.wire)
        }

        /// 浏览器接收端那一行。
        func receiver() async throws -> ReceiverRow {
            await controller.startDiscovery()
            let controller = self.controller
            try await waitUntil("浏览器接收端出现在列表里") {
                await controller.snapshot.receivers.rows.contains { $0.peer.sinkID.raw == "browser.receiver" }
            }
            let rows = await controller.snapshot.receivers.rows
            return try XCTUnwrap(rows.first { $0.peer.sinkID.raw == "browser.receiver" })
        }

        /// 点浏览器接收端那一行，等到「接收端开好了、车载界面的接收端听上了、还没有画面」。返回谈成的格式。
        func cast() async throws -> NegotiatedFormat {
            await controller.cast(to: try await receiver())
            return try await waitUntilWaitingForThePhone()
        }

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

        /// 到现在一共开始过几次、各是谁发起的（`user` / `format`）。
        var starts: [String] { world.notes.notes(about: "cast.start").compactMap { $0["by"] } }

        /// 控制器认像素的每一笔，写成 `1708x960→1704x960` / `1280x400→kept`。
        var fits: [String] {
            world.notes.notes(about: "cast.picture.fit").map { note in
                "\(note["asked"] ?? "?")→\(note["to"] ?? note["outcome"] ?? "?")"
            }
        }

        /// 浏览器接收端往上报过的观众像素。
        var asked: [String] { world.notes.notes(about: "browser.sizing.asked").compactMap { $0["pixels"] } }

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

    /// 观众的窗口是 1708×960——手机没有正好按它直接画的办法：控制器认成 1704×960，重新开始一次，新会话从
    /// 1704×960 起步，手机按它出图，观众拿到的画面就是 1704×960（比窗口窄 4 个像素，页面摆得下、不用缩）。
    /// 观众连回来报的还是 1708×960：不再重来。停了再投：直接从 1704×960 起步，一次都不用重来。
    func testAWindowThePhoneCannotDrawExactlyIsNarrowedOnceAndRememberedForTheNextCast() async throws {
        let rig = Rig()
        let first = try await rig.cast()
        XCTAssertEqual([first.width, first.height], [1920, 1080], "没有记着的像素：照配置的起步")
        let notes = rig.world.notes

        let reported = Date()
        let viewer = try await rig.viewers.join(window: (1708, 960), named: "car")
        try await waitUntil("为换尺寸重新开始") { notes.notes(about: "cast.start").count == 2 }
        let page = rig.viewers.browser(viewer)
        try await waitUntil("接收页被告知") { await page.endCode != nil }
        let farewell = await page.endCode
        XCTAssertEqual(farewell, "resizing", "接收页说的是「正在调整」，不是停止")
        // 接收端只把「报出去之后几秒内的收尾」认成为换尺寸而拆（它那头先取的 5 秒）：控制器这头从它报到拆
        // 之间没有任何要等的东西。这里量的是仿真里的墙上时间，真机上没量过。
        XCTAssertLessThan(Date().timeIntervalSince(reported), 5, "从观众连上、报窗口到旧会话被拆")
        XCTAssertEqual(rig.fits, ["1708x960→1704x960"])

        let second = try await rig.waitUntilWaitingForThePhone()
        XCTAssertEqual([second.width, second.height], [1704, 960], "新会话从认下的像素起步")
        let call = try await rig.phone.call(width: second.width, height: second.height)
        let back = try await rig.viewers.join(window: (1708, 960), named: "car")
        try await rig.waitForFrames(back, 1, "连回来的接收页")
        try await call.sendFrame()
        try await rig.waitForFrames(back, 2, "画面在走")
        let sizes = await rig.viewers.pictureSizes(back)
        XCTAssertEqual(sizes, ["1704x960"], "手机按认下的像素出的图")
        let controller = rig.controller
        try await waitUntil("界面显示在投") {
            if case .streaming? = await controller.snapshot.session?.phase { return true }
            return false
        }
        XCTAssertEqual(rig.starts, ["user", "format"], "观众连回来报同一个窗口：没有再重来")
        XCTAssertEqual(rig.asked, ["1708x960"], "接收端同一个像素只报一次")
        let failure = await controller.snapshot.lastFailure
        XCTAssertNil(failure)
        let size = try XCTUnwrap(
            notes.notes(about: "cast.interface.size").last, "重新开始的那一趟按新像素算了报给手机的毫米")
        XCTAssertEqual(size["pixels"], "1704x960")
        XCTAssertEqual(size["scale"], "1.000", "自动：手机正好按这个像素直接画")

        // 停了再投同一块屏：记着的像素直接用上。
        await call.hangUp()
        await controller.stopCasting()
        let third = try await rig.cast()
        XCTAssertEqual([third.width, third.height], [1704, 960], "下一次投屏从记着的像素起步")
        let again = try await rig.viewers.join(window: (1708, 960), named: "car")
        let pinged = rig.viewers.browser(again)
        await pinged.sendPing(t0: 1)
        try await waitUntil("接收端处理完观众的就绪") { await pinged.pongCount >= 1 }
        XCTAssertEqual(rig.starts, ["user", "format", "user"], "这一次一回都不用重来")
        await rig.finish("要挪的窗口")
    }

    /// 观众的窗口太矮（1280×400，不到 480 高）：手机没有直接画的办法。控制器不认，画面尺寸不动、不重来，
    /// 记一笔（这时是页面自己在缩）；画面照常到这位观众。
    func testAWindowTooShortForThePhoneLeavesThePictureAsItIs() async throws {
        let rig = Rig()
        let first = try await rig.cast()
        let call = try await rig.phone.call(width: first.width, height: first.height)
        let viewer = try await rig.viewers.join(window: (1280, 400), named: "car")
        let notes = rig.world.notes
        try await waitUntil("控制器认过这个窗口") { !notes.notes(about: "cast.picture.fit").isEmpty }
        XCTAssertEqual(rig.fits, ["1280x400→kept"])
        try await rig.waitForFrames(viewer, 1, "观众")
        try await call.sendFrame()
        try await rig.waitForFrames(viewer, 2, "画面在走")
        let sizes = await rig.viewers.pictureSizes(viewer)
        XCTAssertEqual(sizes, ["1920x1080"], "画面还是原来那么大")
        XCTAssertEqual(rig.starts, ["user"], "没有重来")
        let ended = await rig.viewers.browser(viewer).endCode
        XCTAssertNil(ended, "接收页没有被告别过")
        await call.hangUp()
        await rig.finish("太矮的窗口")
    }

    /// 这台接收端配了「屏幕 DPI」：屏幕多少像素就要多少（只取成偶数），不往「正好直接画」的像素上挪；
    /// 报给手机的毫米按新像素和配的 DPI 折。
    func testWithADensityConfiguredTheWindowsPixelsAreAskedForAsTheyAre() async throws {
        let rig = Rig()
        let row = try await rig.receiver()
        await rig.controller.setInterfaceSize(.dotsPerInch(160), for: row.peer)
        _ = try await rig.cast()
        let notes = rig.world.notes
        _ = try await rig.viewers.join(window: (1708, 960), named: "car")
        try await waitUntil("为换尺寸重新开始") { notes.notes(about: "cast.start").count == 2 }
        XCTAssertEqual(rig.fits, ["1708x960→1708x960"])
        let second = try await rig.waitUntilWaitingForThePhone()
        XCTAssertEqual([second.width, second.height], [1708, 960])
        let size = try XCTUnwrap(notes.notes(about: "cast.interface.size").last)
        // 1708 × 25.4 ÷ 160 = 271.1 → 271 毫米；960 × 25.4 ÷ 160 = 152.4 → 152 毫米。
        XCTAssertEqual(
            [size["pixels"], size["choice"], size["dpi"], size["mm"], size["mmHigh"]],
            ["1708x960", "dpi", "160", "271", "152"])
        await rig.finish("配了 DPI 的接收端")
    }
}
