import CastLinkAppCore
import CastLinkAppDemo
import CastLinkCore
import CastLinkPresentation
import Simulation
import XCTest

/// 在手机的预览上操作车载界面的那一页：几时开、几时收、几时替用户放开手指，
/// 屏上写哪几个字。
final class PreviewOperationTests: XCTestCase {
    private let chinese = CastPresentation(copy: .chineseSimplified)
    private let english = CastPresentation(copy: .english)
    private static let easyConn = SinkID("easyconn.reverse")
    private let preview = CastPreview(rowID: "car", width: 1904, height: 672)

    /// 点开就是「操作」、横屏：入口写的就是「操作」，车载界面是宽的。
    func testOpeningGoesStraightToOperatingInLandscape() {
        var operation = PreviewOperation()
        XCTAssertFalse(operation.isOpen)
        operation.open()
        XCTAssertTrue(operation.isOpen)
        XCTAssertEqual(operation.mode, .operating)
        XCTAssertEqual(operation.orientation, .landscape)
        XCTAssertFalse(operation.isBlockedByCar)
    }

    /// 上一次切到「观看」再点「完成」：下一次点开还是「操作」（入口写的是「操作」）。方向留着上一次选的。
    func testReopeningOperatesAgainAndKeepsTheOrientationChosen() {
        var operation = PreviewOperation()
        operation.open()
        operation.select(.watching)
        operation.toggleOrientation()
        XCTAssertEqual(operation.orientation, .portrait)
        operation.close()
        XCTAssertFalse(operation.isOpen)

        operation.open()
        XCTAssertEqual(operation.mode, .operating)
        XCTAssertEqual(operation.orientation, .portrait, "方向不靠转手机，选过的留着")
    }

    /// 从「操作」切走、切横竖、收起的那一下，手指可能还按着：要替用户放开（不放的话车载界面那头这根手指一直按着）。
    /// 本来就没在操作的不用。
    func testLeavingOperationReleasesFingersStillDown() {
        var operation = PreviewOperation()
        XCTAssertFalse(operation.close(), "没开着：什么都不做")
        XCTAssertFalse(operation.select(.watching), "没开着：不理")
        XCTAssertFalse(operation.toggleOrientation(), "没开着：不理")
        XCTAssertEqual(operation.orientation, .landscape)

        operation.open()
        XCTAssertFalse(operation.select(.operating), "本来就是「操作」")
        XCTAssertTrue(operation.toggleOrientation(), "正在操作时切横竖：放开")
        XCTAssertTrue(operation.select(.watching), "从「操作」切走：放开")
        XCTAssertFalse(operation.select(.watching))
        XCTAssertFalse(operation.toggleOrientation(), "观看时切横竖：没有手指要放")
        XCTAssertFalse(operation.select(.operating), "切回「操作」：没有手指要放")
        XCTAssertTrue(operation.close(), "正在操作时收起：放开")

        operation.open()
        operation.select(.watching)
        XCTAssertFalse(operation.close(), "观看时收起：没有手指要放")
    }

    /// 触摸只在「开着 + 操作 + 画面正显示着」时送进车载界面：人看不到当前的画面就不让他点。
    func testTouchesAreAcceptedOnlyWhileOperatingWithThePictureShowing() {
        var operation = PreviewOperation()
        XCTAssertFalse(operation.acceptsTouches(hasPicture: true), "没开着")
        operation.open()
        XCTAssertFalse(operation.acceptsTouches(hasPicture: false), "还没出画")
        XCTAssertTrue(operation.acceptsTouches(hasPicture: true))
        operation.select(.watching)
        XCTAssertFalse(operation.acceptsTouches(hasPicture: true), "观看：不送")
        operation.select(.operating)
        operation.close()
        XCTAssertFalse(operation.acceptsTouches(hasPicture: true), "收起了")
    }

    /// 按下被车机那一头挡掉：说一句；下一次按下成了、到点了、不操作了、收起了，都撤。
    func testARefusedPressIsSaidUntilItNoLongerHolds() {
        var operation = PreviewOperation()
        operation.pressRefused()
        XCTAssertFalse(operation.isBlockedByCar, "没开着：不记")

        operation.open()
        operation.pressRefused()
        XCTAssertTrue(operation.isBlockedByCar)
        operation.pressAccepted()
        XCTAssertFalse(operation.isBlockedByCar, "下一次按下成了")

        operation.pressRefused()
        operation.blockedNoticeExpired()
        XCTAssertFalse(operation.isBlockedByCar, "到点了")

        operation.pressRefused()
        operation.select(.watching)
        XCTAssertFalse(operation.isBlockedByCar, "不操作了")
        operation.pressRefused()
        XCTAssertFalse(operation.isBlockedByCar, "观看时晚到的一句不记")

        operation.select(.operating)
        operation.pressRefused()
        operation.close()
        XCTAssertFalse(operation.isBlockedByCar, "收起了")
        operation.open()
        XCTAssertFalse(operation.isBlockedByCar, "再点开是干净的")
    }

    /// 屏上的字就这几个：车机的名字、「观看」「操作」、切方向写的是点了之后变成什么、「完成」。
    /// 没有「停止投屏」，没有分辨率。
    func testTheScreenSaysOnlyTheseWords() async throws {
        let world = try await DemoWorld.freeze(at: .casting)
        let snapshot = await world.controller.snapshot
        let name = chinese.displayName(of: try XCTUnwrap(snapshot.session).peer)
        var operation = PreviewOperation()
        operation.open()

        let landscape = try XCTUnwrap(
            chinese.previewOperation(operation, preview: preview, snapshot: snapshot, hasPicture: true))
        XCTAssertEqual(landscape.title, name)
        XCTAssertEqual(landscape.watchTitle, "观看")
        XCTAssertEqual(landscape.operateTitle, "操作")
        XCTAssertEqual(landscape.mode, .operating)
        XCTAssertEqual(landscape.orientation, .landscape)
        XCTAssertEqual(landscape.orientationTitle, "竖屏", "横放时写的是点了之后变成什么")
        XCTAssertEqual(landscape.doneTitle, "完成")
        XCTAssertNil(landscape.notice)
        XCTAssertTrue(landscape.isLive)
        XCTAssertTrue(landscape.acceptsTouches)
        XCTAssertEqual(landscape.width, 1904)
        XCTAssertEqual(landscape.height, 672)
        XCTAssertEqual(landscape.pictureLabel, "车载界面，操作中")

        operation.toggleOrientation()
        operation.select(.watching)
        let portrait = try XCTUnwrap(
            chinese.previewOperation(operation, preview: preview, snapshot: snapshot, hasPicture: true))
        XCTAssertEqual(portrait.orientationTitle, "横屏")
        XCTAssertEqual(portrait.mode, .watching)
        XCTAssertFalse(portrait.acceptsTouches)
        XCTAssertEqual(portrait.pictureLabel, "投屏画面", "观看时旁白不说「操作中」")

        let words = [
            landscape.title, landscape.watchTitle, landscape.operateTitle, landscape.orientationTitle,
            landscape.doneTitle, portrait.orientationTitle,
        ]
        for word in words {
            XCTAssertFalse(word.contains("停止"), word)
            XCTAssertFalse(word.contains("×"), word)
        }

        let inEnglish = try XCTUnwrap(
            english.previewOperation(operation, preview: preview, snapshot: snapshot, hasPicture: true))
        XCTAssertEqual(inEnglish.watchTitle, "View")
        XCTAssertEqual(inEnglish.operateTitle, "Control")
        XCTAssertEqual(inEnglish.orientationTitle, "Landscape")
        XCTAssertEqual(inEnglish.doneTitle, "Done")
    }

    /// 画面那一块上的一句：还没出画先说「正在接收画面」（这时被挡不被挡都不说）；出了画、按下被车机挡掉才说
    /// 「车机屏幕正在操作」；切到「观看」就不说。
    func testTheNoticeOverThePicture() async throws {
        let world = try await DemoWorld.freeze(at: .casting)
        let snapshot = await world.controller.snapshot
        var operation = PreviewOperation()
        operation.open()
        func notice(hasPicture: Bool) -> String? {
            chinese.previewOperation(operation, preview: preview, snapshot: snapshot, hasPicture: hasPicture)?
                .notice
        }
        XCTAssertEqual(notice(hasPicture: false), "正在接收画面")
        XCTAssertNil(notice(hasPicture: true))

        operation.pressRefused()
        XCTAssertEqual(notice(hasPicture: true), "车机屏幕正在操作")
        XCTAssertEqual(notice(hasPicture: false), "正在接收画面", "没有画面时先说这一句")
        XCTAssertEqual(
            english.previewOperation(operation, preview: preview, snapshot: snapshot, hasPicture: true)?
                .notice,
            "The car’s screen is in use")

        operation.select(.watching)
        XCTAssertNil(notice(hasPicture: true))
    }

    /// 断了在重连、等网络：这一页留着，照样收触摸（断的是车机那一头，内容源还在出画面）；画面上写首页那一行的那一句，
    /// 名字前面的点不是绿的。这时按下被车机挡掉的那一句先不说（先说断了）。连回来就撤。
    func testWhileTheCarReconnectsTheScreenStaysAndSaysSo() async throws {
        let world = try await DemoWorld.freeze(at: .casting)
        var snapshot = await world.controller.snapshot
        var operation = PreviewOperation()
        operation.open()
        func screen() throws -> PreviewOperationScreen {
            try XCTUnwrap(
                chinese.previewOperation(operation, preview: preview, snapshot: snapshot, hasPicture: true))
        }
        XCTAssertTrue(try screen().isLive)
        XCTAssertNil(try screen().notice)

        var session = try XCTUnwrap(snapshot.session)
        session.phase = .reconnecting(
            attempt: 1, cause: CastFailure(stage: .media, reason: .connectionLost, detail: ""))
        snapshot.session = session
        XCTAssertFalse(try screen().isLive)
        XCTAssertEqual(try screen().notice, chinese.status(of: session).title)
        XCTAssertTrue(try screen().notice?.hasPrefix("连接中断，正在重新连接") ?? false)
        XCTAssertTrue(try screen().acceptsTouches, "内容源还在出画面：照样点得了")
        XCTAssertEqual(try screen().mode, .operating)

        operation.pressRefused()
        XCTAssertEqual(try screen().notice, chinese.status(of: session).title, "先说断了")

        session.phase = .waitingForLink
        snapshot.session = session
        XCTAssertFalse(try screen().isLive)
        XCTAssertEqual(try screen().notice, chinese.status(of: session).title)

        session.phase = .streaming(.hd1080p30)
        snapshot.session = session
        operation.pressAccepted()
        XCTAssertTrue(try screen().isLive)
        XCTAssertNil(try screen().notice, "连回来就撤")
    }

    /// 没开着、没有预览那一块（设置里关了、这一次投屏收场了）：没有这一页——开着的由视图模型收起。
    func testThereIsNoScreenWithoutAnOpenOperationAPreviewAndACast() async throws {
        let world = try await DemoWorld.freeze(at: .casting)
        let casting = await world.controller.snapshot
        var operation = PreviewOperation()
        XCTAssertNil(
            chinese.previewOperation(operation, preview: preview, snapshot: casting, hasPicture: true))

        operation.open()
        XCTAssertNotNil(
            chinese.previewOperation(operation, preview: preview, snapshot: casting, hasPicture: true))
        XCTAssertNil(chinese.previewOperation(operation, preview: nil, snapshot: casting, hasPicture: true))

        let idle = try await DemoWorld.freeze(at: .carNearby)
        let notCasting = await idle.controller.snapshot
        XCTAssertNil(
            chinese.previewOperation(operation, preview: preview, snapshot: notCasting, hasPicture: true))
    }

    /// 卡片预览右上角的「操作」只在正在出画面时点得了：连接中那一块留着（布局不跳），可没有当前的画面。
    func testTheEntryOnTheCardWorksOnlyWhileThePictureIsOut() async throws {
        let casting = try await DemoWorld.freeze(at: .casting)
        var snapshot = await casting.controller.snapshot
        XCTAssertTrue(CastPresentation.canOperatePreview(snapshot))

        var session = try XCTUnwrap(snapshot.session)
        session.phase = .starting(.hd1080p30)
        snapshot.session = session
        XCTAssertFalse(CastPresentation.canOperatePreview(snapshot), "还在等画面")
        session.phase = .reconnecting(
            attempt: 1, cause: CastFailure(stage: .media, reason: .connectionLost, detail: ""))
        snapshot.session = session
        XCTAssertFalse(CastPresentation.canOperatePreview(snapshot), "断了在重连")
        session.phase = .waitingForLink
        snapshot.session = session
        XCTAssertFalse(CastPresentation.canOperatePreview(snapshot), "在等网络")

        let connecting = try await DemoWorld.freeze(at: .connecting)
        let stillConnecting = await connecting.controller.snapshot
        XCTAssertFalse(CastPresentation.canOperatePreview(stillConnecting))
        let idle = try await DemoWorld.freeze(at: .carNearby)
        let notCasting = await idle.controller.snapshot
        XCTAssertFalse(CastPresentation.canOperatePreview(notCasting))
    }

    // MARK: 这一页怎么摆在屏上

    /// 屏上的一块（界面坐标，原点在屏的左上角）。
    private struct Placed: Equatable {
        let left: Double
        let top: Double
        let right: Double
        let bottom: Double
    }

    /// 一部手机此刻的屏：整个屏的宽高，安全区外面四边系统各占多少（界面坐标）。
    private struct Screen {
        let width: Double
        let height: Double
        let outside: PreviewStageLayout.Insets

        /// 带刘海的手机竖着拿：上面摄像头和状态栏那一条 47 点，底下横条 34 点。
        static let iPhone14Upright = Screen(
            width: 390, height: 844, outside: PreviewStageLayout.Insets(top: 47, bottom: 34))
        /// 同一台手机横着拿、界面跟着转了：两边各 47 点，底下横条 21 点。
        static let iPhone14OnItsSide = Screen(
            width: 844, height: 390, outside: PreviewStageLayout.Insets(leading: 47, bottom: 21, trailing: 47)
        )

        var safeWidth: Double { width - outside.leading - outside.trailing }
        var safeHeight: Double { height - outside.top - outside.bottom }
        /// 安全区那一块。
        var safe: Placed {
            Placed(
                left: outside.leading, top: outside.top, right: width - outside.trailing,
                bottom: height - outside.bottom)
        }

        /// 照界面那一头的做法摆（`PreviewOperationView`）：给安全区里的宽高和界面读到的四边。
        /// - Parameter reported: 界面读到的四边；不给就是真的那四个数。
        func layout(
            _ orientation: PreviewOperation.Orientation, reported: PreviewStageLayout.Insets? = nil
        ) -> PreviewStageLayout {
            PreviewStageLayout(
                safeWidth: safeWidth, safeHeight: safeHeight, safeArea: reported ?? outside,
                orientation: orientation)
        }

        /// 这一页自己坐标系里的一块落在屏上的哪里。和界面那一头一样：这一页的中心摆在安全区的中心，再绕中心顺时针
        /// 转 `rotationDegrees`（SwiftUI 的 `rotationEffect`，正的是顺时针）。
        func place(_ layout: PreviewStageLayout, x: ClosedRange<Double>, y: ClosedRange<Double>) -> Placed {
            let centerX = outside.leading + safeWidth / 2
            let centerY = outside.top + safeHeight / 2
            let corners = [(x.lowerBound, y.lowerBound), (x.upperBound, y.upperBound)].map {
                corner -> (x: Double, y: Double) in
                let dx = corner.0 - layout.width / 2
                let dy = corner.1 - layout.height / 2
                switch layout.rotationDegrees {
                case 90: return (centerX - dy, centerY + dx)
                case -90: return (centerX + dy, centerY - dx)
                default: return (centerX + dx, centerY + dy)
                }
            }
            return Placed(
                left: min(corners[0].x, corners[1].x), top: min(corners[0].y, corners[1].y),
                right: max(corners[0].x, corners[1].x), bottom: max(corners[0].y, corners[1].y))
        }

        /// 整个这一页落在屏上的哪里。
        func page(_ layout: PreviewStageLayout) -> Placed {
            place(layout, x: 0...layout.width, y: 0...layout.height)
        }

        /// 上面那一排（两头让开之后的那一段）落在屏上的哪里。
        func bar(_ layout: PreviewStageLayout) -> Placed {
            place(
                layout, x: layout.padding.leading...(layout.width - layout.padding.trailing),
                y: layout.padding.top...(layout.padding.top + PreviewStageLayout.barHeight))
        }

        /// 那一排靠后的那一头——「完成」和切横竖的按钮在这一头——落在屏上的哪里。
        func buttonsEnd(_ layout: PreviewStageLayout) -> Placed {
            let end = layout.width - layout.padding.trailing
            return place(
                layout, x: end...end,
                y: layout.padding.top...(layout.padding.top + PreviewStageLayout.barHeight))
        }
    }

    /// 真机上碰到过：竖放时上面那一排落在状态栏和摄像头那一条里，点不到。
    /// 手机竖着拿、要竖屏：不转；这一页就是安全区那一块，那一排整个在顶上 47 点（摄像头和状态栏）下面，再让开 8 点。
    func testOnAnUprightIPhone14ThePortraitBarSitsBelowTheStatusBarAndTheCamera() {
        let screen = Screen.iPhone14Upright
        let layout = screen.layout(.portrait)
        XCTAssertEqual(layout.rotationDegrees, 0)
        XCTAssertEqual(layout.width, 390)
        XCTAssertEqual(layout.height, 763, "整个屏 844 点，去掉顶上 47、底下 34")
        XCTAssertEqual(layout.padding, PreviewStageLayout.Insets(top: 8), "竖放时画面不用摆在屏的正中，两头不补")
        XCTAssertEqual(screen.page(layout), screen.safe, "这一页不出安全区")
        XCTAssertEqual(
            screen.bar(layout), Placed(left: 0, top: 55, right: 390, bottom: 111),
            "那一排从 55 点起：状态栏和摄像头那一条到 47 点为止，再让开 8 点")
    }

    /// 手机竖着拿（开着方向锁）、要横屏：整块顺时针转 90°，宽的那一边是安全区的长边。那一排顺着手机右边那一条摆，
    /// 离屏边 8 点；两头都在安全区里；按钮那一头在手机底下，离摄像头最远。底下横条那一头外面只占 34 点，补到和
    /// 摄像头那一头的 47 点一样多，画面在屏的正中。
    func testOnAnUprightIPhone14TheTurnedBarRunsDownTheRightEdgeWithItsButtonsFarFromTheCamera() {
        let screen = Screen.iPhone14Upright
        let layout = screen.layout(.landscape)
        XCTAssertEqual(layout.rotationDegrees, 90)
        XCTAssertEqual(layout.width, 763)
        XCTAssertEqual(layout.height, 390)
        XCTAssertEqual(layout.padding, PreviewStageLayout.Insets(top: 8, trailing: 13))
        XCTAssertEqual(screen.page(layout), screen.safe, "转过来也不出安全区")
        XCTAssertEqual(
            screen.bar(layout), Placed(left: 326, top: 47, right: 382, bottom: 797),
            "右边离屏边 8 点；上头从 47 点起（摄像头下面），下头到 797 点（离屏底 47 点，和上头一样多）")
        XCTAssertEqual(screen.buttonsEnd(layout).top, 797, "按钮那一头在手机底下，不在摄像头那一头")
    }

    /// 手机本来就横着（没开方向锁）、界面跟着转了：横屏不用转，那一排在顶上、离屏边 8 点，两头在摄像头和它对面
    /// 那一条里面。这时要竖屏，整块逆时针转回去：那一排顺着界面左边那一条摆，在左边那 47 点（摄像头）右面再让开 8 点。
    func testOnAnIPhone14LyingOnItsSideTheBarKeepsClearOfTheCameraEitherWay() {
        let screen = Screen.iPhone14OnItsSide
        let landscape = screen.layout(.landscape)
        XCTAssertEqual(landscape.rotationDegrees, 0)
        XCTAssertEqual(landscape.width, 750)
        XCTAssertEqual(landscape.height, 369)
        XCTAssertEqual(landscape.padding, PreviewStageLayout.Insets(top: 8), "两边外面一样多，不用补")
        XCTAssertEqual(screen.bar(landscape), Placed(left: 47, top: 8, right: 797, bottom: 64))

        let portrait = screen.layout(.portrait)
        XCTAssertEqual(portrait.rotationDegrees, -90)
        XCTAssertEqual(portrait.width, 369)
        XCTAssertEqual(portrait.height, 750)
        XCTAssertEqual(portrait.padding, PreviewStageLayout.Insets(top: 8))
        XCTAssertEqual(screen.page(portrait), screen.safe)
        XCTAssertEqual(screen.bar(portrait), Placed(left: 55, top: 0, right: 111, bottom: 369))
    }

    /// 横放时两头外面占的不一样多：少的那一头补到一样多，画面在屏的正中。竖放不补。
    func testLandscapeCentersThePictureOnTheScreenWhenTheTwoEndsDiffer() {
        let screen = Screen(
            width: 844, height: 390, outside: PreviewStageLayout.Insets(leading: 47, bottom: 21, trailing: 34)
        )
        XCTAssertEqual(screen.layout(.landscape).padding, PreviewStageLayout.Insets(top: 8, trailing: 13))
        XCTAssertEqual(screen.layout(.portrait).padding, PreviewStageLayout.Insets(top: 8), "竖屏不把两头补成一样多")
    }

    /// 出不出安全区不靠界面读到的那四个数（真机上出过四个全是 0 的事）：全是 0，这一页照样整个在安全区里、那一排照样
    /// 在摄像头和状态栏下面，只是横放时画面不在屏的正中。
    func testWithAllFourInsetsReadAsZeroThePageStillStaysInsideTheSafeArea() {
        let screen = Screen.iPhone14Upright
        let nothing = PreviewStageLayout.Insets()

        let portrait = screen.layout(.portrait, reported: nothing)
        XCTAssertEqual(portrait.rotationDegrees, 0)
        XCTAssertEqual(screen.page(portrait), screen.safe)
        XCTAssertEqual(screen.bar(portrait), Placed(left: 0, top: 55, right: 390, bottom: 111))

        let landscape = screen.layout(.landscape, reported: nothing)
        XCTAssertEqual(landscape.rotationDegrees, 90, "横着竖着照安全区里的宽高也判得出")
        XCTAssertEqual(screen.page(landscape), screen.safe)
        XCTAssertEqual(
            screen.bar(landscape), Placed(left: 326, top: 47, right: 382, bottom: 810),
            "没补那 13 点：下头到 810 点（安全区的底），还是在横条上面")

        // 手机本来就横着时也一样：横着竖着照安全区里的宽高判，横屏不转、竖屏逆时针转回去
        let onItsSide = Screen.iPhone14OnItsSide
        let flat = onItsSide.layout(.landscape, reported: nothing)
        XCTAssertEqual(flat.rotationDegrees, 0)
        XCTAssertEqual(onItsSide.page(flat), onItsSide.safe)
        let turnedBack = onItsSide.layout(.portrait, reported: nothing)
        XCTAssertEqual(turnedBack.rotationDegrees, -90)
        XCTAssertEqual(onItsSide.page(turnedBack), onItsSide.safe)
    }

    /// 入口和旁白的字。
    func testTheEntryWordsInBothLanguages() {
        XCTAssertEqual(CastCopy.chineseSimplified.previewOperate, "操作")
        XCTAssertEqual(CastCopy.chineseSimplified.previewOperateLabel, "操作车载界面")
        XCTAssertEqual(CastCopy.english.previewOperate, "Control")
        XCTAssertEqual(CastCopy.english.previewOperateLabel, "Control the in-car interface")
        XCTAssertEqual(CastCopy.english.previewOperatingLabel, "In-car interface, control on")
    }

    /// 卡片暂停时显示层留着最后一帧供卡片展示，但向模型报给「操作」页的必须是「本次播放已收到新画面」
    /// （视图与视图模型只在 Mac 上编，这里按接线钉住暂停/离屏复位与仅在入队成功时置位）。
    func testPausedPreviewDoesNotReportStaleFrameAsLiveToOperationPage() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let home = try String(
            contentsOf: root.appendingPathComponent("Sources/AppUI/Views/HomeView.swift"),
            encoding: .utf8)
        let live = try String(
            contentsOf: root.appendingPathComponent("Sources/AppUI/Views/LivePreviewView.swift"),
            encoding: .utf8)
        let viewModel = try String(
            contentsOf: root.appendingPathComponent("Sources/AppUI/CastViewModel.swift"),
            encoding: .utf8)

        XCTAssertTrue(
            home.contains("hasLivePicture: $hasLivePicture"),
            "HomeView 须把独立于暂停封面的 hasLivePicture 传给 LivePreviewView")
        XCTAssertTrue(
            home.contains("hasPicture: hasLivePicture"),
            "HomeView 报给模型的须是 hasLivePicture，而非暂停残留的 hasPicture")
        XCTAssertTrue(
            live.contains("if hasLivePicture { hasLivePicture = false }"),
            "LivePreviewView 暂停、不活动、清屏或离屏时须复位 hasLivePicture")
        XCTAssertTrue(
            live.contains("if !hasLivePicture { hasLivePicture = true }"),
            "LivePreviewView 须在新帧入队成功后才置位 hasLivePicture")
        XCTAssertTrue(
            viewModel.contains("let livePicture = playing && hasPicture && preview != nil"),
            "CastViewModel.cardPreviewChanged 须仅在播放中且有画面时视作实时画面")
        XCTAssertTrue(
            viewModel.contains("if !cardPreviewPlaying { cardPreviewHasPicture = false }"),
            "CastViewModel.openPreviewOperation 从暂停态点开时须清掉旧画面标记")
    }
}
