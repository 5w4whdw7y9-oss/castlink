import CarPlayLoopback
import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import EasyConnSink
import Foundation
import Simulation
import XCTest

/// 在手机的预览上直接操作投出去的画面，从 App 的控制器走到底：`CastController.previewTouch(_:)` → 编排器
/// （和车机屏来的触摸进同一条队，进队之前裁决谁在操作）→ CarPlay 接收端（`CarPlayLoopbackSource`）→ 事件通道
/// → 脚本手机收到的触控报告。车机是虚拟亿连车机，它屏上的触摸走真的控制口。
///
/// 编排器、控制器各自那一层的规矩在 `SessionPreviewTouchTests`、`CastControllerPreviewTouchTests`（用的是
/// 测试源）；这里看的是整条链路上手机**真收到**的报告：预览的一下到没到、落在哪、和车机屏上的手指有没有
/// 搅在一起。
///
/// 手机是脚本手机、车机是虚拟车机；真手机上点下去界面动不动没有验过。
final class PreviewTouchThroughControllerTests: XCTestCase {
    private static let sourceID = SourceID("carplay.loopback")

    private struct Rig {
        let clock = VirtualClock()
        let wire = InMemoryFabric()
        let notes = RecordingNotes()
        let car: VirtualEasyConnCar
        let controller: CastController
        let phone: ScriptedCarPlayPhone

        /// 车机要宽屏车机的半屏 1908×672（应答 1904×672），一直拉帧，开着首帧校验。
        init() {
            let car = VirtualEasyConnCar(
                width: 1908, height: 672, pullCount: 1_000_000, enforceFirstFrameCheck: true,
                reconnectable: true)
            let env = RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: wire, notes: notes)
            car.start(env: env)
            let identities = CarPlayIdentities()
            let source = SourceOption(id: PreviewTouchThroughControllerTests.sourceID) {
                CarPlayLoopbackSource(
                    accessoryID: identities.accessoryID, accessoryLTSK: identities.accessoryLTSK,
                    accessoryLTPK: identities.accessoryLTPK,
                    knownControllers: [identities.controllerID: identities.controllerLTPK])
            }
            // 再次邀请同一台车机前的冷却不是这里要看的，时钟又不走：关掉。
            controller = CastController(
                CastEnvironment(
                    runtime: env, sinks: [EasyConnReverseSink(inviteCooldown: nil)], sources: [source],
                    store: InMemoryKeyValueStore(),
                    reconnect: ReconnectPolicy(maxReconnects: 4, backoff: .milliseconds(0))))
            self.car = car
            phone = ScriptedCarPlayPhone(fabric: wire, identities: identities, manners: .faithful)
        }

        /// 投到车机，手机的车载界面接上来、出两帧画面，等界面显示在投。返回手机的这一通。
        func castUntilStreaming(file: StaticString = #filePath, line: UInt = #line) async throws
            -> ScriptedCarPlayPhone.Call
        {
            try await controller.cast(toHost: "car", port: 10930, via: SinkID("easyconn.reverse"))
            let (controller, notes, steps) = (self.controller, self.notes, self.steps())
            try await waitUntil("车机连上、接收端听上，等手机的车载界面", file: file, line: line) {
                steps.next()
                let snapshot = await controller.snapshot
                if snapshot.lastFailure != nil { return true }
                guard case .starting? = snapshot.session?.phase else { return false }
                return notes.notes(about: "carplay.receiver.listening").count
                    == notes.notes(about: "cast.start").count
            }
            guard case .starting? = await controller.snapshot.session?.phase else {
                let failure = await controller.snapshot.lastFailure
                throw WaitTimeout(description: "没投起来：\(String(describing: failure))")
            }
            let call = try await phone.callAtTheAnnouncedSize()
            try await call.sendFrame()
            try await call.sendFrame()
            try await waitUntilStreaming(file: file, line: line)
            return call
        }

        /// 边等边拨的钟：一拍 1 毫秒，最多拨半秒。连车机、车机连回来这两段，被测代码挂的定时器只有几毫秒；封了顶，
        /// 等的时候机器再忙（看得再多眼），钟也走不到亿连判活的门槛（几秒）——走到了接收端会去重建画面口，用例
        /// 看到的就不是它要看的那件事了。
        func steps() -> BoundedSteps {
            clock.steps(of: .milliseconds(1), upTo: .milliseconds(500))
        }

        func waitUntilStreaming(file: StaticString = #filePath, line: UInt = #line) async throws {
            let controller = self.controller
            try await waitUntil("画面到手，界面显示在投", file: file, line: line) {
                if case .streaming? = await controller.snapshot.session?.phase { return true }
                return false
            }
        }

        /// 预览上的一下。位置是画面里的比例。
        func preview(
            _ phase: TouchEvent.Phase, x: Double, y: Double, finger: Int = 0
        ) -> PreviewTouchOutcome {
            controller.previewTouch(
                TouchEvent(phase: phase, point: NormalizedPoint(x: x, y: y), pointerID: finger))
        }

        /// 「按下被挡」这一头记了几笔（`session.touch.blocked from=…`）。
        func blocked(from side: String) -> Int {
            notes.notes(about: "session.touch.blocked").filter { $0["from"] == side }.count
        }

        func finish() async {
            await controller.stopCasting()
            await phone.shutdown()
        }
    }

    /// 一份触控报告（12 字节，每槽 `[槽位, 按下, xL, xH, yL, yH]`）解读成 `0:down@476,336 1:up`。
    private static func describe(_ report: Data) -> String {
        let bytes = [UInt8](report)
        guard bytes.count == 12 else { return "不是 12 字节（\(bytes.count)）" }
        return (0..<2).map { slot -> String in
            let base = slot * 6
            guard bytes[base + 1] != 0 else { return "\(slot):up" }
            let x = Int(bytes[base + 2]) | Int(bytes[base + 3]) << 8
            let y = Int(bytes[base + 4]) | Int(bytes[base + 5]) << 8
            return "\(slot):down@\(x),\(y)"
        }.joined(separator: " ")
    }

    /// 等手机收到第 `count` 份触控报告，核它是 `state`。事件通道上的命令按先后到，一份一份地等：手指只是移动、
    /// 通道正忙时排着的中间位置只留最新，一口气送几下再数份数是数不准的。
    private func expect(
        _ call: ScriptedCarPlayPhone.Call, report count: Int, is state: String, _ what: String,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        try await waitUntil("\(what)：手机收到第 \(count) 份触控报告", file: file, line: line) {
            call.touchReports.count >= count
        }
        let reports = call.touchReports
        XCTAssertEqual(reports.count, count, "\(what)：不该多出别的报告", file: file, line: line)
        XCTAssertEqual(Self.describe(reports[count - 1]), state, what, file: file, line: line)
    }

    /// 预览上按下、移动、抬起：每一下控制器都答「送进去了」，手机一份一份收到，位置是画面里的比例乘上
    /// 画面的宽高（1904×672）。接着两根手指一起：两个槽都按着、各自移动——地图的捏合缩放走的就是这个。
    func testTouchesOnThePreviewReachThePhoneWhereTheyWereMade() async throws {
        let rig = Rig()
        let call = try await rig.castUntilStreaming()
        XCTAssertEqual([call.width, call.height], [1904, 672])
        let before = call.touchReports.count

        XCTAssertEqual(rig.preview(.began, x: 0.25, y: 0.5), .delivered)
        try await expect(call, report: before + 1, is: "0:down@476,336 1:up", "预览按下")
        XCTAssertEqual(rig.preview(.moved, x: 0.5, y: 0.25), .delivered)
        try await expect(call, report: before + 2, is: "0:down@952,168 1:up", "预览移动")
        XCTAssertEqual(rig.preview(.ended, x: 0.5, y: 0.25), .delivered)
        try await expect(call, report: before + 3, is: "0:up 1:up", "预览抬起")

        XCTAssertEqual(rig.preview(.began, x: 0.25, y: 0.5, finger: 0), .delivered)
        try await expect(call, report: before + 4, is: "0:down@476,336 1:up", "头一指按下")
        XCTAssertEqual(rig.preview(.began, x: 0.75, y: 0.5, finger: 1), .delivered)
        try await expect(call, report: before + 5, is: "0:down@476,336 1:down@1428,336", "第二指按下，头一指还按着")
        XCTAssertEqual(rig.preview(.moved, x: 0.375, y: 0.5, finger: 0), .delivered)
        try await expect(call, report: before + 6, is: "0:down@714,336 1:down@1428,336", "头一指往里收")
        XCTAssertEqual(rig.preview(.moved, x: 0.625, y: 0.5, finger: 1), .delivered)
        try await expect(call, report: before + 7, is: "0:down@714,336 1:down@1190,336", "第二指往里收")
        XCTAssertEqual(rig.preview(.ended, x: 0.375, y: 0.5, finger: 0), .delivered)
        try await expect(call, report: before + 8, is: "0:up 1:down@1190,336", "头一指抬起")
        XCTAssertEqual(rig.preview(.ended, x: 0.625, y: 0.5, finger: 1), .delivered)
        try await expect(call, report: before + 9, is: "0:up 1:up", "都抬起了")

        XCTAssertEqual(
            rig.notes.notes(about: "session.touch.preview").map { $0["state"] }, ["first"],
            "这一次投屏里预览头一回按下记一笔，只记一笔")
        XCTAssertEqual(rig.blocked(from: "preview"), 0)
        await rig.finish()
    }

    /// 车机屏上有手指按着时，预览上的一下不到手机：按下得到「接收端在操作」，它后面的移动、抬起不算数。
    /// 车机的手指抬起之后，预览重新按下才送得进去。
    func testWhileAFingerIsOnTheCarScreenThePreviewsTouchDoesNotReachThePhone() async throws {
        let rig = Rig()
        let call = try await rig.castUntilStreaming()
        let before = call.touchReports.count

        let pressed = await rig.car.touch(.down, viewX: 400, viewY: 300)
        XCTAssertTrue(pressed, "车机屏上的按下没发出去")
        try await expect(call, report: before + 1, is: "0:down@400,300 1:up", "车机屏上按下")

        XCTAssertEqual(rig.preview(.began, x: 0.9, y: 0.9), .receiverIsOperating, "车机屏上按着：预览这一下不算")
        XCTAssertEqual(rig.preview(.moved, x: 0.8, y: 0.8), .ignored)
        XCTAssertEqual(rig.preview(.ended, x: 0.8, y: 0.8), .ignored)
        XCTAssertEqual(rig.blocked(from: "preview"), 1, "被挡的按下记一笔")

        // 手机那头没有多出东西：车机接着移动的这一下是第 2 份——预览那三下要是进了队，排在它前面。
        let moved = await rig.car.touch(.move, viewX: 500, viewY: 300)
        XCTAssertTrue(moved)
        try await expect(call, report: before + 2, is: "0:down@500,300 1:up", "车机屏上接着移动")
        let lifted = await rig.car.touch(.up, viewX: 500, viewY: 300)
        XCTAssertTrue(lifted)
        try await expect(call, report: before + 3, is: "0:up 1:up", "车机屏上抬起")

        XCTAssertEqual(rig.preview(.began, x: 0.25, y: 0.5), .delivered, "车机的手指抬起了：轮到预览")
        try await expect(call, report: before + 4, is: "0:down@476,336 1:up", "预览重新按下")
        XCTAssertEqual(rig.preview(.ended, x: 0.25, y: 0.5), .delivered)
        try await expect(call, report: before + 5, is: "0:up 1:up", "预览抬起")
        await rig.finish()
    }

    /// 反过来：预览上按着时，车机屏上的一下不到手机；预览抬起之后车机屏上重新按下才算。
    func testWhileAFingerIsOnThePreviewTheCarScreensTouchDoesNotReachThePhone() async throws {
        let rig = Rig()
        let call = try await rig.castUntilStreaming()
        let before = call.touchReports.count

        XCTAssertEqual(rig.preview(.began, x: 0.25, y: 0.5), .delivered)
        try await expect(call, report: before + 1, is: "0:down@476,336 1:up", "预览按下")

        let notes = rig.notes
        let pressed = await rig.car.touch(.down, viewX: 400, viewY: 300)
        XCTAssertTrue(pressed)
        // 车机的这一下是另一条路来的（控制口 → 亿连宿 → 编排器）：等它过了裁决、记了「被挡」，再往下看。
        try await waitUntil("车机屏上的按下过了裁决，被挡") {
            notes.notes(about: "session.touch.blocked").contains { $0["from"] == "receiver" }
        }
        let lifted = await rig.car.touch(.up, viewX: 400, viewY: 300)
        XCTAssertTrue(lifted)

        // 预览接着移动的这一下是第 2 份：车机那两下要是进了队，手机这里会多出东西、位置也会被带跑。
        XCTAssertEqual(rig.preview(.moved, x: 0.5, y: 0.5), .delivered)
        try await expect(call, report: before + 2, is: "0:down@952,336 1:up", "预览接着移动")
        XCTAssertEqual(rig.preview(.ended, x: 0.5, y: 0.5), .delivered)
        try await expect(call, report: before + 3, is: "0:up 1:up", "预览抬起")

        let again = await rig.car.touch(.down, viewX: 400, viewY: 300)
        XCTAssertTrue(again)
        try await expect(call, report: before + 4, is: "0:down@400,300 1:up", "预览抬起之后车机屏上重新按下")
        let up = await rig.car.touch(.up, viewX: 400, viewY: 300)
        XCTAssertTrue(up)
        try await expect(call, report: before + 5, is: "0:up 1:up", "车机屏上抬起")
        await rig.finish()
    }

    /// 预览按着的时候车机屏上也按了一下（被挡），接着车机掉线、连回来：收尾时替车机「放开手指」的那一步不能
    /// 放到预览按着的那根上——两头的手指编号都是 0，内容源又从没见过车机的这一下。连回来之后车机那根手指接着
    /// 来的移动没有按下在前，不算数；抬起再按才算。
    func testTheCarDroppingOffWhileItsTouchIsBlockedDoesNotLiftThePreviewsFinger() async throws {
        let rig = Rig()
        let call = try await rig.castUntilStreaming()
        let before = call.touchReports.count

        XCTAssertEqual(rig.preview(.began, x: 0.25, y: 0.5), .delivered)
        try await expect(call, report: before + 1, is: "0:down@476,336 1:up", "预览按下")
        let pressed = await rig.car.touch(.down, viewX: 400, viewY: 300)
        XCTAssertTrue(pressed)
        let (notes, controller, car) = (rig.notes, rig.controller, rig.car)
        try await waitUntil("车机屏上的按下过了裁决，被挡") {
            notes.notes(about: "session.touch.blocked").contains { $0["from"] == "receiver" }
        }

        await car.dropSession()
        let steps = rig.steps()
        try await waitUntil("车机掉线之后连回来了") {
            steps.next()
            return await controller.snapshot.session?.reconnects == 1
        }
        // 连回来的车机要一个关键帧才出得了画面：手机再出一帧，界面回到在投。
        try await call.sendFrame()
        try await rig.waitUntilStreaming()

        // 预览那根手指一直按着：它接着移动的这一下是手机收到的第 2 份——车机的收尾要是「放开」过它，这里先到的
        // 会是一份都松开的报告。
        XCTAssertEqual(rig.preview(.moved, x: 0.5, y: 0.5), .delivered)
        try await expect(call, report: before + 2, is: "0:down@952,336 1:up", "预览接着移动：没被车机的收尾放开过")
        XCTAssertEqual(rig.preview(.ended, x: 0.5, y: 0.5), .delivered)
        try await expect(call, report: before + 3, is: "0:up 1:up", "预览抬起")

        // 车机那根手指还按在屏上：连回来之后接着来的移动、抬起没有按下在前，不到手机；重新按下才算。
        try await waitUntil("新的会话上车机的触摸发得出去") { await car.touch(.move, viewX: 420, viewY: 300) }
        let lifted = await car.touch(.up, viewX: 420, viewY: 300)
        XCTAssertTrue(lifted)
        let again = await car.touch(.down, viewX: 600, viewY: 300)
        XCTAssertTrue(again)
        try await expect(call, report: before + 4, is: "0:down@600,300 1:up", "车机抬起再按：这一下才算")
        let up = await car.touch(.up, viewX: 600, viewY: 300)
        XCTAssertTrue(up)
        try await expect(call, report: before + 5, is: "0:up 1:up", "车机屏上抬起")
        await rig.finish()
    }

    /// 预览上按着的时候不操作了（切回只看、点了完成）：界面再也送不来「抬起」，控制器替它放开——手机看到这根
    /// 手指松开，操作权让出来，车机屏上点得动。之后迟到的移动、抬起不算数；重新按下照常。
    func testWhenThePreviewStopsOperatingWithAFingerDownThePhoneSeesItLift() async throws {
        let rig = Rig()
        let call = try await rig.castUntilStreaming()
        let before = call.touchReports.count

        XCTAssertEqual(rig.preview(.began, x: 0.25, y: 0.5), .delivered)
        try await expect(call, report: before + 1, is: "0:down@476,336 1:up", "预览按下")
        rig.controller.previewStoppedOperating()
        try await expect(call, report: before + 2, is: "0:up 1:up", "不操作了：替它放开")
        XCTAssertEqual(rig.preview(.moved, x: 0.3, y: 0.5), .ignored, "放开之后迟到的移动")
        XCTAssertEqual(rig.preview(.ended, x: 0.3, y: 0.5), .ignored, "放开之后迟到的抬起")

        let pressed = await rig.car.touch(.down, viewX: 400, viewY: 300)
        XCTAssertTrue(pressed)
        try await expect(call, report: before + 3, is: "0:down@400,300 1:up", "操作权让出来了：车机屏上按得动")
        let lifted = await rig.car.touch(.up, viewX: 400, viewY: 300)
        XCTAssertTrue(lifted)
        try await expect(call, report: before + 4, is: "0:up 1:up", "车机屏上抬起")

        XCTAssertEqual(rig.preview(.began, x: 0.75, y: 0.5), .delivered, "再进来操作：重新按下照常")
        try await expect(call, report: before + 5, is: "0:down@1428,336 1:up", "预览重新按下")
        await rig.finish()
    }

    /// 预览收起来（退到后台、滚出屏幕、暂停……）也一样：界面说一声「要收起了」，按着的手指跟着放开。
    func testHidingThePreviewWithAFingerDownLiftsItToo() async throws {
        let rig = Rig()
        let call = try await rig.castUntilStreaming()
        let before = call.touchReports.count

        XCTAssertEqual(rig.preview(.began, x: 0.5, y: 0.5), .delivered)
        try await expect(call, report: before + 1, is: "0:down@952,336 1:up", "预览按下")
        rig.controller.previewWillHide(.background)
        try await expect(call, report: before + 2, is: "0:up 1:up", "预览收起：替它放开")
        XCTAssertEqual(rig.preview(.ended, x: 0.5, y: 0.5), .ignored)
        await rig.finish()
    }

    /// 没在投的时候预览上的一下哪儿也不去：投之前、点了停止之后都是「没在投」，不留着以后再发。
    func testATouchOnThePreviewGoesNowhereWhenNothingIsBeingCast() async throws {
        let rig = Rig()
        XCTAssertEqual(rig.preview(.began, x: 0.5, y: 0.5), .notCasting, "还没投")
        let call = try await rig.castUntilStreaming()
        let before = call.touchReports.count
        XCTAssertEqual(rig.preview(.began, x: 0.5, y: 0.5), .delivered)
        try await expect(call, report: before + 1, is: "0:down@952,336 1:up", "投着的时候按下")

        await rig.controller.stopCasting()
        XCTAssertEqual(rig.preview(.moved, x: 0.6, y: 0.5), .notCasting, "点了停止")
        XCTAssertEqual(rig.preview(.began, x: 0.5, y: 0.5), .notCasting)
        await rig.phone.shutdown()
    }
}
