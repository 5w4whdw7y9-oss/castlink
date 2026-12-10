import CastLinkPresentation
import XCTest

/// 首页标题那一行的摆法（`HomeTitleLayout`）：导航栏里的小标题几时露出来；「在找车机」的标记里一道波纹走到哪
/// 画多大、多实。
final class HomeTitleLayoutTests: XCTestCase {
    private typealias Row = HomeTitleLayout.LargeTitleRow

    private func shows(_ row: Row, compact: Bool = false, scrolledPast: Bool = false) -> Bool {
        HomeTitleLayout.showsSmallTitle(
            isCompactHeight: compact, largeTitle: row, hasScrolledPast: scrolledPast)
    }

    private func under(title: Double = 180, bar: Double? = 103) -> Bool {
        HomeTitleLayout.largeTitleIsUnderBar(largeTitleBottom: title, barBottom: bar)
    }

    /// 屏上任何时候都看得到标题：那一行大字看得见（在列表里画着、没到导航栏底下）才不露小标题；它到了导航栏底下、
    /// 不在了，小标题都露着。刚打开的头一下不露——列表在顶上，那一行这就画出来，先露再收会闪一下。
    func testTheSmallTitleIsHiddenOnlyWhileTheLargeOneCanBeSeen() {
        XCTAssertFalse(shows(.notYetSeen), "刚打开")
        XCTAssertFalse(shows(.onScreen(isUnderBar: false)))
        XCTAssertFalse(shows(.onScreen(isUnderBar: nil)), "刚回到屏上、还没量：照滚动位置（没滚过去）")
        XCTAssertTrue(shows(.onScreen(isUnderBar: true)))
        XCTAssertTrue(shows(.gone))
    }

    /// 那一行没有人报了（量不到）就是不在了、小标题露着——不照上一回报的算：一甩就过去的时候，它被列表收走之前
    /// 最后一回报的还是「没到导航栏底下」，照那一回算，大字没了、小标题也不露，整屏没有标题。
    func testARowThatStopsReportingIsGoneWhateverItSaidLast() {
        let flicked = Row.notYetSeen.afterReport(isUnderBar: false).afterReport(isUnderBar: nil)
        XCTAssertEqual(flicked, .gone)
        XCTAssertTrue(shows(flicked), "一甩就过去：最后一回报的是「没到」，接着没有人报了")
        XCTAssertEqual(Row.onScreen(isUnderBar: true).afterReport(isUnderBar: nil), .gone)
        XCTAssertEqual(Row.notYetSeen.afterReport(isUnderBar: nil), .gone)
        XCTAssertEqual(Row.gone.afterReport(isUnderBar: false), .onScreen(isUnderBar: false), "又报了：回到屏上")
        XCTAssertEqual(Row.gone.afterReport(isUnderBar: true), .onScreen(isUnderBar: true))
    }

    /// 那一行被列表收走：不在了。又被画出来：在屏上，在不在导航栏底下等它自己报、等滚动位置说（这中间不凭它
    /// 自己就把小标题收回去——它多半是从导航栏底下那一头回来的，滚动位置这时还说着「滚过去了」）。
    func testARowTakenAwayByTheListIsGoneUntilItComesBack() {
        XCTAssertEqual(Row.onScreen(isUnderBar: false).afterDisappearing(), .gone)
        XCTAssertEqual(Row.notYetSeen.afterDisappearing(), .gone)
        XCTAssertEqual(Row.gone.afterAppearing(), .onScreen(isUnderBar: nil))
        XCTAssertEqual(Row.onScreen(isUnderBar: true).afterAppearing(), .onScreen(isUnderBar: true), "量到的不丢")
        XCTAssertEqual(Row.notYetSeen.afterAppearing(), .notYetSeen)
        XCTAssertTrue(shows(Row.gone.afterAppearing(), scrolledPast: true), "回来时还在导航栏底下")
        XCTAssertFalse(shows(Row.gone.afterAppearing(), scrolledPast: false), "回到顶上了")
    }

    /// 列表从顶上滚过去了（照系统给的滚动位置），小标题就露着，不管那一行自己怎么说：它自己量的位置在滚动的
    /// 时候不一定跟得上，会停在「没到导航栏底下」。
    func testHavingScrolledPastShowsTheSmallTitleWhateverTheRowSays() {
        for row in [Row.notYetSeen, .onScreen(isUnderBar: false), .onScreen(isUnderBar: nil), .gone] {
            XCTAssertTrue(shows(row, scrolledPast: true), "\(row)")
        }
    }

    /// 手机横放：没有那一行大字，小标题一直露着。横过来之后那一行照「不在」记着：转回竖放时列表可能正滚在
    /// 下面、它还没被画出来，小标题不能跟着收回去；它被画出来了（回到顶上）才收。
    func testInLandscapeAndUntilTheRowIsBackTheSmallTitleIsShown() {
        for row in [Row.notYetSeen, .onScreen(isUnderBar: false), .onScreen(isUnderBar: true), .gone] {
            XCTAssertTrue(shows(row, compact: true), "\(row)")
            XCTAssertEqual(row.afterTurningSideways(), .gone, "\(row)")
        }
        let turnedBack = Row.notYetSeen.afterTurningSideways()
        XCTAssertTrue(shows(turnedBack), "横着打开、转成竖放，那一行还没被画出来")
        XCTAssertFalse(shows(turnedBack.afterAppearing()), "它被画出来了，列表在顶上")
        XCTAssertTrue(shows(turnedBack.afterAppearing(), scrolledPast: true), "它被画出来了，可还在导航栏底下")
    }

    /// 滚过去多远算那一行大字看不见了：进去一半就算（字的上半截已经被切掉）——不等整行进去，小标题早露一点
    /// 不要紧，中间不能有一段哪个都认不出。还不知道它多高时照平常字号下的高度算；再矮也不小于 8 点。
    func testTheLargeTitleCountsAsHiddenOnceHalfOfItHasScrolledUnderTheBar() {
        XCTAssertEqual(HomeTitleLayout.largeTitleHidesAfterScrolling(rowHeight: 47), 23.5, accuracy: 1e-9)
        XCTAssertEqual(HomeTitleLayout.largeTitleHidesAfterScrolling(rowHeight: 80), 40, accuracy: 1e-9)
        XCTAssertEqual(HomeTitleLayout.largeTitleHidesAfterScrolling(rowHeight: nil), 23.5, accuracy: 1e-9)
        XCTAssertEqual(HomeTitleLayout.largeTitleHidesAfterScrolling(rowHeight: 10), 8, accuracy: 1e-9)
        XCTAssertEqual(HomeTitleLayout.largeTitleHidesAfterScrolling(rowHeight: 0), 8, accuracy: 1e-9)
    }

    /// 那一行大字还露在导航栏下面：不算在它底下。下沿到了导航栏的下沿、再往上才算。
    func testTheLargeTitleIsUnderTheBarOnceItsBottomReachesTheBarsBottom() {
        XCTAssertFalse(under(title: 180))
        XCTAssertFalse(under(title: 104), "还露着一点")
        XCTAssertTrue(under(title: 103), "刚好滚进去")
        XCTAssertTrue(under(title: 40))
        XCTAssertTrue(under(title: -500))
    }

    /// 导航栏的下沿还没量到（刚打开的那一下）：照「不在底下」算。
    func testBeforeTheBarIsMeasuredTheLargeTitleCountsAsStillShowing() {
        XCTAssertFalse(under(title: 180, bar: nil))
        XCTAssertFalse(under(title: -500, bar: nil))
    }

    /// 一道波纹：从中心那个点（半径 2）匀速扩到最外面（半径 11，图形边长 24）；越往外越淡、到头淡到没有；
    /// 刚生出来的头一小段由淡到实。没有「亮 / 灭」的台阶：相邻两小步之间半径、深浅都只差一点。
    func testARippleGrowsSteadilyAndFadesOutWithoutSteps() {
        XCTAssertEqual(HomeTitleLayout.ripple(at: 0).radius, 2, accuracy: 1e-9)
        XCTAssertEqual(HomeTitleLayout.ripple(at: 1).radius, 11, accuracy: 1e-9)
        XCTAssertEqual(HomeTitleLayout.ripple(at: 0).opacity, 0, accuracy: 1e-9)
        XCTAssertEqual(HomeTitleLayout.ripple(at: 1).opacity, 0, accuracy: 1e-9)
        XCTAssertEqual(HomeTitleLayout.ripple(at: 0.14).opacity, 0.9, accuracy: 1e-9, "最实的那一刻")
        var last = HomeTitleLayout.ripple(at: 0)
        var peaked = false
        for step in 1...200 {
            let now = HomeTitleLayout.ripple(at: Double(step) / 200)
            XCTAssertEqual(now.radius - last.radius, 9.0 / 200, accuracy: 1e-9, "匀速往外")
            XCTAssertLessThan(abs(now.opacity - last.opacity), 0.04, "深浅没有台阶（第 \(step) 步）")
            if now.opacity < last.opacity { peaked = true }
            if peaked { XCTAssertLessThanOrEqual(now.opacity, last.opacity, "过了最实的那一刻只会越来越淡") }
            last = now
        }
        XCTAssertEqual(HomeTitleLayout.ripple(at: -3).radius, 2, accuracy: 1e-9, "出了界的照两头算")
        XCTAssertEqual(HomeTitleLayout.ripple(at: 7).opacity, 0, accuracy: 1e-9)
    }

    /// 一圈走到哪照钟点算：1.8 秒一圈，过了一圈从头来；几时开始画都接得上（不记从哪一刻起的）。
    func testThePhaseFollowsTheClock() {
        XCTAssertEqual(HomeTitleLayout.ripplePhase(at: 0), 0, accuracy: 1e-9)
        XCTAssertEqual(HomeTitleLayout.ripplePhase(at: 0.45), 0.25, accuracy: 1e-9)
        XCTAssertEqual(HomeTitleLayout.ripplePhase(at: 1.8 * 1000 + 0.9), 0.5, accuracy: 1e-6)
        XCTAssertEqual(HomeTitleLayout.ripplePhase(at: -0.45), 0.75, accuracy: 1e-9, "钟点是负的也落在 0…1 里")
        for step in 0..<400 {
            let phase = HomeTitleLayout.ripplePhase(at: 800_000_000 + Double(step) * 0.033)
            XCTAssertTrue(phase >= 0 && phase < 1, "\(phase)")
        }
    }

    /// 一道波纹是中心左右两侧各一段弧：各张开 100°，上下留着空（张到 180° 就连成整圈了）。
    func testARippleIsTwoArcsBesideTheCentre() {
        XCTAssertEqual(HomeTitleLayout.rippleArcSpan, 100, accuracy: 1e-9)
    }

    /// 三道错开等分的一段，一道走完 1.8 秒：任何时刻都有两道以上看得见（不会整个空掉）。停着不动的那一刻也是。
    func testThereAreAlwaysAtLeastTwoRipplesOnTheWay() {
        XCTAssertEqual(HomeTitleLayout.rippleCount, 3)
        XCTAssertEqual(HomeTitleLayout.ripplePeriod, 1.8, accuracy: 1e-9)
        func visible(at phase: Double) -> Int {
            (0..<HomeTitleLayout.rippleCount).filter { index in
                let progress = (phase + Double(index) / Double(HomeTitleLayout.rippleCount))
                    .truncatingRemainder(dividingBy: 1)
                return HomeTitleLayout.ripple(at: progress).opacity > 0.15
            }.count
        }
        for step in 0..<300 {
            XCTAssertGreaterThanOrEqual(visible(at: Double(step) / 300), 2, "第 \(step) 步")
        }
        XCTAssertEqual(visible(at: HomeTitleLayout.rippleStillPhase), 2, "停着的那一刻：两道看得清的")
    }
}
