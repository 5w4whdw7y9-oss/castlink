#if canImport(SwiftUI)
import CastLinkAppCore
import CastLinkAppDemo
import CastLinkAppUI
import CastLinkCore
import CastLinkPorts
import CastLinkPresentation
import Foundation
import Simulation
import XCTest

/// 仿真里那台车机的投屏协议。写在类外面：用例类隔离在主线程上，等待用的闭包不在。
private let easyConn = SinkID("easyconn.reverse")

/// 在预览上操作车载界面，视图模型这一层：整屏那一页上的一下触摸真的到了正在投的那一次的内容源；
/// 切到「观看」、切横竖、点「完成」、卡片的预览停了、投屏收场，还按着的手指都替用户放开；车机那一头正按着时按下，
/// 屏上说一句、这一下不送。
///
/// 建的是真的 `CastViewModel`（只在有 SwiftUI 的平台上编得到，这个测试包在 Linux 上是空的），控制器是演示世界里
/// 的那一个：虚拟车机 + 合成内容源，内容源记下送给它的每一下触摸（`DemoWorld.touches`）。
/// 视图本身不在这里验：手指的位置怎么换成比例在 `PreviewTouchMapperTests`，这一页几时开几时收、屏上写什么在
/// `PreviewOperationTests`，两头同时按怎么裁在 `SessionPreviewTouchTests`。
@MainActor
final class PreviewOperationInAppTests: XCTestCase {
    private struct TimedOut: Error, CustomStringConvertible {
        let description: String
    }

    private struct Rig {
        let world: DemoWorld
        let model: CastViewModel
        let car: ReceiverRow
        let preview: CastPreview
    }

    /// 等主线程上的一个条件（视图模型的状态、内容源记下的触摸）。轮询，最多等 `seconds` 秒真实时间。
    private func until(_ what: String, seconds: Double = 10, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < deadline else { throw TimedOut(description: "等不到：\(what)") }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
    }

    private func touch(_ phase: TouchEvent.Phase, _ x: Double, _ y: Double, slot: Int = 0) -> TouchEvent {
        TouchEvent(phase: phase, point: NormalizedPoint(x: x, y: y), pointerID: slot)
    }

    /// 车机找到了、视图模型订着快照，还没投。
    /// - Parameter start: 调试启动参数 `-CastLinkOperate …` 给视图模型的那一样；平常不给。
    private func listedRig(start: PreviewOperationStart? = nil) async throws -> Rig {
        let world = DemoWorld(clock: VirtualClock())
        world.startCar()
        await world.controller.startDiscovery()
        world.announceCar()
        try await world.waitUntil("车机出现在列表里") { snapshot in
            snapshot.receivers.rows.contains { $0.peer.sinkID == easyConn }
        }
        let listed = await world.controller.snapshot
        let car = try XCTUnwrap(listed.receivers.rows.first { $0.peer.sinkID == easyConn })
        let model = CastViewModel(
            controller: world.controller, initial: listed, copy: .chineseSimplified,
            previewOperationStart: start)
        model.start()
        return Rig(
            world: world, model: model, car: car,
            preview: CastPreview(rowID: car.peer.id, width: 1908, height: 672))
    }

    /// 投起来、出着画面，视图模型也看到了。卡片的预览还是占位（没在播）。
    private func cast(_ rig: Rig) async throws {
        await rig.world.controller.cast(to: rig.car)
        try await until("视图模型看到出画面了") { rig.model.canOperatePreview }
    }

    /// 投着、卡片的预览在播、显示层里有画面，整屏那一页点开了。
    private func operatingRig() async throws -> Rig {
        let rig = try await listedRig()
        try await cast(rig)
        rig.model.cardPreviewChanged(rig.preview, playing: false, hasPicture: false)
        XCTAssertTrue(rig.model.openPreviewOperation(on: rig.preview), "出着画面：点得开")
        // 卡片那一头跟着让预览播起来、显示层里出了画面
        rig.model.cardPreviewChanged(rig.preview, playing: true, hasPicture: true)
        return rig
    }

    private func finish(_ rig: Rig) async {
        rig.model.stop()
        await rig.world.controller.stopCasting()
    }

    // MARK: 送进去

    /// 整屏那一页上按下、移动、抬起：三下按先后原样到了内容源（位置、槽位都不改）。
    /// 视图模型不把触摸交给控制器（或者交错了入口），内容源一下都收不到，红。
    func testTouchesOnTheFullScreenPageReachTheSourceInOrder() async throws {
        let rig = try await operatingRig()
        let screen = try XCTUnwrap(rig.model.previewOperationScreen)
        XCTAssertTrue(screen.acceptsTouches)
        XCTAssertEqual(screen.mode, .operating)

        let sent = [touch(.began, 0.25, 0.75), touch(.moved, 0.5, 0.5), touch(.ended, 0.5, 0.5)]
        for one in sent { rig.model.previewTouch(one) }
        try await until("三下都到了内容源") { rig.world.touches.count >= 3 }
        XCTAssertEqual(rig.world.touches, sent)
        await finish(rig)
    }

    /// 两根手指各占一个槽，互不串。
    func testTwoFingersKeepTheirSlots() async throws {
        let rig = try await operatingRig()
        let sent = [
            touch(.began, 0.2, 0.2, slot: 0), touch(.began, 0.8, 0.8, slot: 1),
            touch(.moved, 0.3, 0.3, slot: 0), touch(.moved, 0.7, 0.7, slot: 1),
            touch(.ended, 0.3, 0.3, slot: 0), touch(.ended, 0.7, 0.7, slot: 1),
        ]
        for one in sent { rig.model.previewTouch(one) }
        try await until("六下都到了内容源") { rig.world.touches.count >= 6 }
        XCTAssertEqual(rig.world.touches, sent)
        await finish(rig)
    }

    // MARK: 不该送的时候

    /// 只「观看」时、显示层里还没有画面时，按下不送进车载界面。
    func testNothingIsSentWhileWatchingOrBeforeThePictureShows() async throws {
        let rig = try await operatingRig()
        rig.model.selectPreviewMode(.watching)
        XCTAssertEqual(rig.model.previewOperationScreen?.acceptsTouches, false)
        rig.model.previewTouch(touch(.began, 0.5, 0.5))
        rig.model.previewTouch(touch(.ended, 0.5, 0.5))

        rig.model.selectPreviewMode(.operating)
        rig.model.cardPreviewChanged(rig.preview, playing: true, hasPicture: false)
        let waiting = try XCTUnwrap(rig.model.previewOperationScreen)
        XCTAssertFalse(waiting.acceptsTouches, "人看不到当前的画面，不让他点")
        XCTAssertEqual(waiting.notice, rig.model.copy.previewWaiting)
        rig.model.previewTouch(touch(.began, 0.5, 0.5))
        rig.model.previewTouch(touch(.ended, 0.5, 0.5))

        // 拿一下肯定会到的垫在后面：它到了、前面那两回还是没到，才说明是没送（不是还在路上）
        rig.model.cardPreviewChanged(rig.preview, playing: true, hasPicture: true)
        let marker = touch(.began, 0.1, 0.9)
        rig.model.previewTouch(marker)
        try await until("垫在后面的那一下到了") { !rig.world.touches.isEmpty }
        XCTAssertEqual(rig.world.touches, [marker])
        await finish(rig)
    }

    /// 预览暂停（显示层里还留着旧的最后一帧）后直接点「操作」：在新画面送达前不得放行触控，也不得隐去「正在接收画面」，
    /// 避免用户照着旧图盲点进当前页面；新画面一到立刻恢复操作。
    func testOpeningFromPausedPreviewWaitsForAFreshLiveFrameBeforeAcceptingTouches() async throws {
        let rig = try await listedRig()
        try await cast(rig)
        rig.model.cardPreviewChanged(rig.preview, playing: true, hasPicture: true)
        // 暂停：视图层保留旧画面以展示暂停封面，但已无实时画面。
        rig.model.cardPreviewChanged(rig.preview, playing: false, hasPicture: true)

        XCTAssertTrue(rig.model.openPreviewOperation(on: rig.preview))
        let waiting = try XCTUnwrap(rig.model.previewOperationScreen)
        XCTAssertFalse(waiting.acceptsTouches, "暂停后的旧帧不得直接放行触控")
        XCTAssertEqual(waiting.notice, rig.model.copy.previewWaiting)
        rig.model.previewTouch(touch(.began, 0.5, 0.5))
        rig.model.previewTouch(touch(.ended, 0.5, 0.5))

        // 卡片把播放拉起，但新关键帧尚未到。
        rig.model.cardPreviewChanged(rig.preview, playing: true, hasPicture: false)
        XCTAssertEqual(rig.model.previewOperationScreen?.acceptsTouches, false)
        XCTAssertEqual(rig.model.previewOperationScreen?.notice, rig.model.copy.previewWaiting)
        rig.model.previewTouch(touch(.began, 0.4, 0.4))
        rig.model.previewTouch(touch(.ended, 0.4, 0.4))

        // 新关键帧送入显示层后，放行触控且前面两下盲点都没进内容源。
        rig.model.cardPreviewChanged(rig.preview, playing: true, hasPicture: true)
        let live = try XCTUnwrap(rig.model.previewOperationScreen)
        XCTAssertTrue(live.acceptsTouches)
        XCTAssertNil(live.notice)
        let marker = touch(.began, 0.2, 0.8)
        rig.model.previewTouch(marker)
        try await until("新画面到了之后按下的那一下到了内容源") { !rig.world.touches.isEmpty }
        XCTAssertEqual(rig.world.touches, [marker])
        await finish(rig)
    }

    /// 没在投、还在连接时「操作」点不开。
    func testThePageOnlyOpensWhileThePictureIsOn() async throws {
        let rig = try await listedRig()
        XCTAssertFalse(rig.model.canOperatePreview)
        XCTAssertFalse(rig.model.openPreviewOperation(on: rig.preview))
        XCTAssertNil(rig.model.previewOperationScreen)
        XCTAssertFalse(rig.model.previewOperation.isOpen)
        await finish(rig)
    }

    // MARK: 替用户放开手指

    /// 手指还按着就切到「观看」、切了横竖、点了「完成」：每一种都给内容源补一个「取消」，不留一根按着不放的手指。
    func testLeavingOperationLetsGoOfTheFingerThatIsStillDown() async throws {
        let rig = try await operatingRig()
        let down = touch(.began, 0.4, 0.6)
        let cancelled = touch(.cancelled, 0.4, 0.6)

        rig.model.previewTouch(down)
        rig.model.selectPreviewMode(.watching)
        try await until("切到观看：按着的那一根取消了") { rig.world.touches.count >= 2 }
        XCTAssertEqual(rig.world.touches, [down, cancelled])

        rig.model.selectPreviewMode(.operating)
        rig.model.previewTouch(down)
        rig.model.togglePreviewOrientation()
        try await until("切横竖：按着的那一根取消了") { rig.world.touches.count >= 4 }
        XCTAssertEqual(rig.world.touches, [down, cancelled, down, cancelled])
        XCTAssertEqual(rig.model.previewOperationScreen?.orientation, .portrait)
        XCTAssertEqual(rig.model.previewOperationScreen?.mode, .operating, "切横竖不改「观看 / 操作」")

        rig.model.previewTouch(down)
        rig.model.closePreviewOperation()
        try await until("点完成：按着的那一根取消了") { rig.world.touches.count >= 6 }
        XCTAssertEqual(rig.world.touches, [down, cancelled, down, cancelled, down, cancelled])
        XCTAssertNil(rig.model.previewOperationScreen)
        await finish(rig)
    }

    /// 卡片的预览停了（退到后台、锁屏、连着恢复不过来）：整屏那一页显示的就是它，跟着收起，按着的手指放开。
    func testThePageClosesAndLetsGoWhenTheCardPreviewStops() async throws {
        let rig = try await operatingRig()
        let down = touch(.began, 0.4, 0.6)
        rig.model.previewTouch(down)
        rig.model.cardPreviewChanged(rig.preview, playing: false, hasPicture: false)
        XCTAssertNil(rig.model.previewOperationScreen)
        XCTAssertFalse(rig.model.previewOperation.isOpen)
        try await until("按着的那一根取消了") { rig.world.touches.count >= 2 }
        XCTAssertEqual(rig.world.touches, [down, touch(.cancelled, 0.4, 0.6)])
        await finish(rig)
    }

    /// 卡片那一块没了（设置里关了预览、换了页面）：同样收起。
    func testThePageClosesWhenTheCardPreviewGoesAway() async throws {
        let rig = try await operatingRig()
        rig.model.cardPreviewChanged(nil, playing: false, hasPicture: false)
        XCTAssertNil(rig.model.previewOperationScreen)
        XCTAssertFalse(rig.model.previewOperation.isOpen)
        await finish(rig)
    }

    /// 这一次投屏收场了：整屏那一页收起；下一次开投它不自己冒出来（卡片的预览这时又在了）。
    /// 收场时不收的话它一直记着「开着」，下一次一出画面就整屏盖上来，红。
    func testThePageDoesNotComeBackByItselfOnTheNextCast() async throws {
        let rig = try await operatingRig()
        await rig.world.controller.stopCasting()
        try await until("视图模型看到投屏收场了") { rig.model.snapshot.session == nil }
        XCTAssertFalse(rig.model.previewOperation.isOpen)

        // 第二次只等到「又有会话了」，不等出画面：同一台车机再邀请前要等满 200 毫秒的冷却，按注入的时钟睡
        // （`EasyConnReverseSink.defaultInviteCooldown`）；这里的虚拟时钟没人推，等出画面
        // 等不到。这一页在不在只看「开着 + 有会话」，不看出没出画面，所以这样等判断没有放松。
        await rig.world.controller.cast(to: rig.car)
        try await until("视图模型看到又开投了") { rig.model.snapshot.session != nil }
        rig.model.cardPreviewChanged(rig.preview, playing: true, hasPicture: true)
        XCTAssertNil(rig.model.previewOperationScreen, "上一次开着的不带到这一次")
        await finish(rig)
    }

    // MARK: 调试启动参数：一出画面自己点开（模拟器里点不了按钮，看这一页靠它）

    /// 卡片的预览先在播、画面后到（App 里就是这个先后：卡片在连接中就出现）：出了画面那一页自己打开，摆成要的
    /// 竖屏；只做这一次——收起之后卡片再报，不再自己打开。
    func testTheDebugStartOpensThePageByItselfWhenThePictureArrives() async throws {
        let rig = try await listedRig(start: .portrait)
        rig.model.cardPreviewChanged(rig.preview, playing: true, hasPicture: false)
        XCTAssertFalse(rig.model.previewOperation.isOpen, "还没出画面：开不了，留着")

        await rig.world.controller.cast(to: rig.car)
        try await until("出了画面，那一页自己开了") { rig.model.previewOperation.isOpen }
        let screen = try XCTUnwrap(rig.model.previewOperationScreen)
        XCTAssertEqual(screen.orientation, .portrait)
        XCTAssertEqual(screen.mode, .operating)

        rig.model.closePreviewOperation()
        rig.model.cardPreviewChanged(rig.preview, playing: true, hasPicture: true)
        XCTAssertFalse(rig.model.previewOperation.isOpen, "只替用户点开一次")
        await finish(rig)
    }

    /// 反过来的先后：已经出着画面，卡片的预览这才报它在播——当场打开，摆成「观看」（横屏，不收触摸）。
    func testTheDebugStartOpensThePageWhenTheCardStartsPlaying() async throws {
        let rig = try await listedRig(start: .watching)
        try await cast(rig)
        XCTAssertFalse(rig.model.previewOperation.isOpen, "卡片还没报：没有显示层可用")

        rig.model.cardPreviewChanged(rig.preview, playing: true, hasPicture: true)
        let screen = try XCTUnwrap(rig.model.previewOperationScreen)
        XCTAssertEqual(screen.mode, .watching)
        XCTAssertEqual(screen.orientation, .landscape)
        XCTAssertFalse(screen.acceptsTouches)
        await finish(rig)
    }

    /// 卡片的预览没在播（还是占位）时不替用户点开：那一页显示的是卡片的显示层，没在播就没有画面。播起来才开。
    func testTheDebugStartWaitsForTheCardPreviewToPlay() async throws {
        let rig = try await listedRig(start: .landscape)
        try await cast(rig)
        rig.model.cardPreviewChanged(rig.preview, playing: false, hasPicture: false)
        XCTAssertFalse(rig.model.previewOperation.isOpen)

        rig.model.cardPreviewChanged(rig.preview, playing: true, hasPicture: false)
        let screen = try XCTUnwrap(rig.model.previewOperationScreen)
        XCTAssertEqual(screen.mode, .operating)
        XCTAssertEqual(screen.orientation, .landscape)
        await finish(rig)
    }

    /// 没给那个参数（平常）：出着画面、卡片在播，那一页也不会自己打开。
    func testThePageNeverOpensByItselfWithoutTheDebugStart() async throws {
        let rig = try await listedRig()
        try await cast(rig)
        rig.model.cardPreviewChanged(rig.preview, playing: true, hasPicture: true)
        XCTAssertFalse(rig.model.previewOperation.isOpen)
        XCTAssertNil(rig.model.previewOperationScreen)
        await finish(rig)
    }

    // MARK: 车机那一头正在操作

    /// 车机屏幕上有手指按着时在手机上按下：这一下不送，屏上说「车机屏幕正在操作」，记一回被挡；到点那一句撤掉。
    /// 车机放手、手机这根被挡的手指也抬起之后再按，照常送进去。
    func testAPressWhileTheCarScreenIsHeldIsRefusedAndSaidSo() async throws {
        let rig = try await operatingRig()
        let sentOut = await rig.world.touchCarScreen(down: true)
        XCTAssertTrue(sentOut, "车机那一下发出去了")
        try await until("车机的按下到了内容源") { rig.world.touches.count >= 1 }

        rig.model.previewTouch(touch(.began, 0.5, 0.5))
        XCTAssertTrue(rig.model.previewOperation.isBlockedByCar)
        XCTAssertEqual(rig.model.previewRefusals, 1)
        XCTAssertEqual(rig.model.previewOperationScreen?.notice, rig.model.copy.previewBlockedByCar)
        rig.model.previewBlockedNoticeExpired()
        XCTAssertNil(rig.model.previewOperationScreen?.notice)
        rig.model.previewTouch(touch(.ended, 0.5, 0.5))

        let lifted = await rig.world.touchCarScreen(down: false)
        XCTAssertTrue(lifted)
        try await until("车机的抬起到了内容源") { rig.world.touches.count >= 2 }
        XCTAssertEqual(rig.world.touches.map(\.phase), [.began, .ended], "手机上被挡的那一次一下都没进去")

        let mine = touch(.began, 0.25, 0.25)
        rig.model.previewTouch(mine)
        try await until("车机放手之后手机上的按下到了") { rig.world.touches.count >= 3 }
        XCTAssertEqual(rig.world.touches.last, mine)
        XCTAssertFalse(rig.model.previewOperation.isBlockedByCar)
        XCTAssertEqual(rig.model.previewRefusals, 1)
        await finish(rig)
    }

    // MARK: 首页转方向：预览换了一块

    /// 首页竖放时预览在卡里、横放时在右边单独一栏，手机一转就换一块（各带各的号）。新的那一块已经报了「在播、有画面」
    /// （`-CastLinkPreview on` 时一出来就在播），旧的那一块随后才报「没了」：这一句迟到的不算数——接着点开整屏那一页，
    /// 按下去的一下照样到内容源。
    /// 不认是哪一块说的，旧的那一句就把「在播、有画面」清成「没有」：那一页开是开了，却当作没有画面、不收触摸，红。
    func testALateGoneFromTheOldBlockDoesNotWipeTheNewOne() async throws {
        let rig = try await listedRig()
        try await cast(rig)
        let old = UUID()
        let new = UUID()
        rig.model.cardPreviewChanged(rig.preview, playing: true, hasPicture: true, from: old)
        rig.model.cardPreviewChanged(rig.preview, playing: true, hasPicture: true, from: new)
        rig.model.cardPreviewChanged(nil, playing: false, hasPicture: false, from: old)

        XCTAssertTrue(rig.model.openPreviewOperation(on: rig.preview))
        XCTAssertEqual(rig.model.previewOperationScreen?.acceptsTouches, true, "新的那一块有画面：收触摸")
        let down = touch(.began, 0.5, 0.5)
        rig.model.previewTouch(down)
        try await until("按下的那一下到了内容源") { !rig.world.touches.isEmpty }
        XCTAssertEqual(rig.world.touches, [down])

        // 对照：此刻在的这一块自己说「没了」是算数的——那一页收起
        rig.model.cardPreviewChanged(nil, playing: false, hasPicture: false, from: new)
        XCTAssertFalse(rig.model.previewOperation.isOpen)
        XCTAssertNil(rig.model.previewOperationScreen)
        await finish(rig)
    }

    // MARK: 卡片的预览：紧跟着「开始投屏」的那一下

    /// 竖放时点「开始投屏」那一下卡展开，按钮原来的位置换成了预览的占位（「停止投屏」在卡底的排法）：连点的第二下
    /// 落在占位上，不该把预览点播起来——和紧跟着点到的「停止投屏」同一条规矩，一秒内的不当真；过了一秒照常。
    /// 不拦的话连点一下开始（真机上量到过隔 0.66、0.80 秒的两下），预览就自己播起来了。
    func testATapOnThePreviewRightAfterStartingIsIgnored() async throws {
        let rig = try await listedRig()
        XCTAssertFalse(rig.model.ignoresPreviewTap(), "没点过开始：点预览照常")
        rig.model.cast(to: rig.car)
        XCTAssertTrue(rig.model.ignoresPreviewTap(), "刚点了开始：紧跟着的那一下不当真")
        try await Task.sleep(nanoseconds: 1_100_000_000)
        XCTAssertFalse(rig.model.ignoresPreviewTap(), "过了一秒：照常")
        await finish(rig)
    }
}
#endif
