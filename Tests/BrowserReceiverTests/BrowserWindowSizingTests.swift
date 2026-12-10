import CastLinkCore
import Foundation
import XCTest

@testable import BrowserReceiver

/// 「按观众窗口定编码尺寸」的算法部分，和窗口大小在线上的写法。
final class BrowserWindowSizingTests: XCTestCase {
    private func target(_ windows: [(Int, Int)], ceiling: (Int, Int) = (1920, 1080)) -> [Int]? {
        BrowserWindowSizing.target(
            windows: windows.map { BrowserWire.ViewPixels(width: $0.0, height: $0.1) },
            ceilingWidth: ceiling.0, ceilingHeight: ceiling.1
        ).map { [$0.width, $0.height] }
    }

    func testNoWindowKnownMeansNoTarget() {
        XCTAssertNil(target([]), "没有观众报过窗口：维持现状")
        XCTAssertNil(target([(0, 0), (800, 0), (0, 600)]), "报了 0 的不算")
    }

    func testAWindowInsideTheCeilingIsUsedAsItIsWithEvenSides() {
        XCTAssertEqual(target([(1908, 672)]), [1908, 672], "宽屏车机半屏那么宽的窗口：照窗口的形状编")
        XCTAssertEqual(target([(1280, 800)]), [1280, 800])
        XCTAssertEqual(target([(955, 673)]), [954, 672], "宽高取偶数")
    }

    func testAWindowLargerThanTheCeilingIsScaledDownKeepingItsShape() {
        XCTAssertEqual(target([(2560, 1440)]), [1920, 1080])
        XCTAssertEqual(target([(3840, 1080)]), [1920, 540], "只缩不放，比例是窗口的")
        XCTAssertEqual(target([(2000, 2000)]), [1080, 1080])
        XCTAssertEqual(target([(1280, 800)], ceiling: (640, 360)), [576, 360])
    }

    func testTheCeilingDoesNotCareWhichWayUpTheWindowIs() {
        XCTAssertEqual(target([(1080, 1920)]), [1080, 1920], "竖着的窗口：上限也竖过来")
        XCTAssertEqual(target([(1440, 2560)]), [1080, 1920])
        XCTAssertEqual(target([(600, 900)]), [600, 900])
        XCTAssertEqual(target([(1920, 1080)], ceiling: (1080, 1920)), [1920, 1080], "上限配成竖的也一样")
    }

    func testTheLargestWindowWins() {
        XCTAssertEqual(target([(640, 360), (1280, 800), (954, 672)]), [1280, 800])
        XCTAssertEqual(target([(0, 0), (954, 672)]), [954, 672])
        XCTAssertEqual(target([(1000, 1000), (1900, 500)]), [1000, 1000], "比的是面积")
    }

    func testATinyWindowStillGetsAnEncodableSize() {
        XCTAssertEqual(target([(30, 20)]), [64, 64])
        XCTAssertEqual(target([(400, 10)]), [400, 64])
    }

    func testOnlyAChangeOfMoreThanTheGivenShareCounts() {
        func differs(_ candidate: (Int, Int), _ current: (Int, Int)) -> Bool {
            BrowserWindowSizing.differsEnough(candidate, from: current, minimumChange: 0.2)
        }
        XCTAssertFalse(differs((1000, 500), (1000, 500)))
        XCTAssertFalse(differs((1200, 500), (1000, 500)), "正好两成：不算")
        XCTAssertTrue(differs((1201, 500), (1000, 500)))
        XCTAssertFalse(differs((800, 500), (1000, 500)))
        XCTAssertTrue(differs((799, 500), (1000, 500)), "变小也一样")
        XCTAssertTrue(differs((1000, 601), (1000, 500)), "只有高变了也算")
        XCTAssertFalse(differs((1100, 550), (1000, 500)))
        XCTAssertTrue(differs((2, 2), (0, 0)))
    }

    // MARK: 跟着看的那块屏出流：报多少像素

    private func screen(_ window: (Int, Int), ceiling: (Int, Int) = (1920, 1080)) -> [Int]? {
        BrowserWindowSizing.screenTarget(
            window: BrowserWire.ViewPixels(width: window.0, height: window.1), ceilingWidth: ceiling.0,
            ceilingHeight: ceiling.1
        ).map { [$0.width, $0.height] }
    }

    /// 窗口是多少屏幕像素就是多少：各边各自封在上限以内、取偶数，不保比例（内容源按这个像素原样画，
    /// 画面不大于窗口，页面摆得下一比一）。和 `target` 不同：那个是等比缩进框里。
    func testTheScreenTargetIsTheWindowItselfWithEachSideCappedOnItsOwn() {
        XCTAssertEqual(screen((1904, 672)), [1904, 672], "宽屏车机上的浏览器窗口")
        XCTAssertEqual(screen((1707, 961)), [1706, 960], "取偶数")
        XCTAssertEqual(screen((2560, 1440)), [1920, 1080])
        XCTAssertEqual(screen((3840, 1080)), [1920, 1080], "只有宽超了：只封宽，高不跟着缩")
        XCTAssertEqual(screen((1600, 1200)), [1600, 1080], "只有高超了：只封高")
        XCTAssertEqual(screen((1921, 1081)), [1920, 1080])
        XCTAssertEqual(screen((30, 20)), [64, 64], "再小也不小于编码器认的最小边")
        XCTAssertNil(screen((0, 600)))
        XCTAssertNil(screen((800, 0)))
        XCTAssertNil(screen((-800, 600)))
    }

    /// 竖着的窗口拿横竖对调的上限去封，报出去还是竖的。正方形算横的。
    func testAPortraitWindowStaysPortrait() {
        XCTAssertEqual(screen((1179, 2556)), [1080, 1920])
        XCTAssertEqual(screen((720, 1280)), [720, 1280])
        XCTAssertEqual(screen((1081, 1082)), [1080, 1082], "竖的：宽封在 1080、高封在 1920")
        XCTAssertEqual(screen((1200, 1200)), [1200, 1080], "正方形算横的")
        XCTAssertEqual(screen((1179, 2556), ceiling: (1080, 1920)), [1080, 1920], "上限写成竖的也一样")
        XCTAssertEqual(screen((2560, 1440), ceiling: (1080, 1920)), [1920, 1080])
    }

    // MARK: 线上的写法

    private func ready(_ extra: String) throws -> BrowserWire.Inbound {
        try BrowserWire.decodeControl(
            Data(#"{"type":"ready","decoder":"webcodecs","viewer":"v","h265":false\#(extra)}"#.utf8))
    }

    func testTheFirstMessageCarriesTheWindowInScreenPixels() throws {
        XCTAssertEqual(
            try ready(#","viewW":954,"viewH":672,"dpr":1"#),
            .ready(decoder: "webcodecs", viewer: "v", h265: false, view: .init(width: 954, height: 672)))
        XCTAssertEqual(
            try ready(#","viewW":640,"viewH":400,"dpr":2"#),
            .ready(decoder: "webcodecs", viewer: "v", h265: false, view: .init(width: 1280, height: 800)),
            "CSS 像素乘设备像素比")
        XCTAssertEqual(
            try ready(#","viewW":1273,"viewH":716,"dpr":1.5"#),
            .ready(decoder: "webcodecs", viewer: "v", h265: false, view: .init(width: 1910, height: 1074)))
    }

    /// 页面地址带 `follow=0` 的观众在第一条消息里说「画面多大不跟我的屏幕走」。没说、说的不是真假值，都按跟算
    /// （0 / 1 和别的真假值一样认，`h265` 那一项也是这么读的）。
    func testTheFirstMessageSaysWhetherThePictureFollowsThisViewer() throws {
        XCTAssertEqual(
            try ready(#","follow":false"#),
            .ready(decoder: "webcodecs", viewer: "v", h265: false, view: nil, follows: false))
        XCTAssertEqual(
            try ready(#","follow":true"#),
            .ready(decoder: "webcodecs", viewer: "v", h265: false, view: nil, follows: true))
        XCTAssertEqual(
            try ready(#","follow":0"#),
            .ready(decoder: "webcodecs", viewer: "v", h265: false, view: nil, follows: false))
        for odd in [#","follow":"no""#, #","follow":null"#, #","follow":[]"#, #","follow":1"#, ""] {
            XCTAssertEqual(
                try ready(odd),
                .ready(decoder: "webcodecs", viewer: "v", h265: false, view: nil, follows: true), odd)
        }
    }

    /// 观众给自己起的编号是对面发来的字，跨会话记着用：过长的截到 64 个字，不是字符串的当没有。
    func testTheViewerNameInTheFirstMessageIsBounded() throws {
        let long = String(repeating: "x", count: 500)
        let parsed = try BrowserWire.decodeControl(
            Data(#"{"type":"ready","decoder":"webcodecs","viewer":"\#(long)"}"#.utf8))
        XCTAssertEqual(
            parsed, .ready(decoder: "webcodecs", viewer: String(repeating: "x", count: 64), h265: false))
        let numeric = try BrowserWire.decodeControl(Data(#"{"type":"ready","viewer":42}"#.utf8))
        XCTAssertEqual(numeric, .ready(decoder: "mse", viewer: "", h265: false))
    }

    func testAnOldPageWithoutTheWindowStillParses() throws {
        XCTAssertEqual(try ready(""), .ready(decoder: "webcodecs", viewer: "v", h265: false, view: nil))
        XCTAssertEqual(
            try ready(#","viewW":0,"viewH":0"#),
            .ready(decoder: "webcodecs", viewer: "v", h265: false, view: nil))
        XCTAssertEqual(
            try ready(#","viewW":"wide","viewH":null,"dpr":"x""#),
            .ready(decoder: "webcodecs", viewer: "v", h265: false, view: nil), "不是数的当没报")
    }

    func testANonsensicalWindowCannotBlowUpTheNumbers() throws {
        // 边长封顶 16384、像素比不在 0.25…8 之间的按 1：再离谱的数也只会得到一个有限的尺寸。
        XCTAssertEqual(
            try ready(#","viewW":1e300,"viewH":-5,"dpr":1e9"#),
            .ready(decoder: "webcodecs", viewer: "v", h265: false, view: nil))
        XCTAssertEqual(
            try ready(#","viewW":1e300,"viewH":1e300,"dpr":1e9"#),
            .ready(decoder: "webcodecs", viewer: "v", h265: false, view: .init(width: 16384, height: 16384)))
        XCTAssertEqual(
            try ready(#","viewW":100000,"viewH":100000,"dpr":8"#),
            .ready(decoder: "webcodecs", viewer: "v", h265: false, view: .init(width: 131072, height: 131072))
        )
    }
}
