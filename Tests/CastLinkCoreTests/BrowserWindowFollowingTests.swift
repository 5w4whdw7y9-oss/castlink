import BrowserReceiver
import CastLinkCore
import CastLinkPorts
import Foundation
import XCTest

@testable import Simulation

/// 浏览器接收端「画面编多大跟着观众的窗口走」：会话经 `formatChanges` 报出它要的尺寸。
///
/// 规矩：取在线观众里最大的窗口（屏幕像素），不超过配置的上限；宽或高差出两成、而且稳定了一秒才改；
/// 第一次知道窗口大小时不等。这里用虚拟时钟一步一步核对「什么时候改、改成多少」。
/// 编排器拿到新尺寸之后让内容源重来的那一段在 `BrowserFaultScenarioTests`；真浏览器在 `Tools/browser-e2e`。
final class BrowserWindowFollowingTests: XCTestCase {
    private static let ceiling = NegotiatedFormat(
        width: 1920, height: 1080, fps: 30, videoCodec: .h264, hasAudio: false)

    private final class Sizes: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [String] = []
        private var ended = false
        func add(_ format: NegotiatedFormat) {
            lock.withLock { seen.append("\(format.width)x\(format.height)") }
        }
        func finish() { lock.withLock { ended = true } }
        var all: [String] { lock.withLock { seen } }
        var isFinished: Bool { lock.withLock { ended } }
    }

    /// 定时器由用例亲手触发的钟，撤掉的也照样触发得了：用来摆出「闹钟已经到点、回调正要跑，
    /// 同一刻别处把它撤了」——真的钟上撤得晚了一步就是这样。
    private final class HandFiredClock: TimeSource, @unchecked Sendable {
        private struct Token: CancelToken {
            func cancel() {}
        }
        private let lock = NSLock()
        private var scheduled: [@Sendable () -> Void] = []

        var count: Int { lock.withLock { scheduled.count } }
        func now() -> Instant { Instant(nanos: 0) }

        func schedule(after: TimeSpan, _ work: @escaping @Sendable () -> Void) -> CancelToken {
            lock.withLock { scheduled.append(work) }
            return Token()
        }

        /// 触发第 `index` 个挂上的定时器，不管它后来有没有被撤。
        func fire(_ index: Int) {
            let work = lock.withLock { scheduled[index] }
            work()
        }
    }

    private struct Rig {
        let clock = VirtualClock()
        let listener = InMemoryBrowserListener()
        let session: BrowserMultiViewerSession
        /// 会话先后报出的尺寸（第一个是一开始的）。
        let sizes = Sizes()

        /// - Parameter timeSource: 不给就用 `clock`（虚拟时钟）。
        init(
            sizing: BrowserSizing = .followsLargestWindow(), timeSource: (any TimeSource)? = nil
        ) async throws {
            let env = RuntimeEnv(
                clock: timeSource ?? clock, random: DeterministicRandom(), fabric: InMemoryFabric())
            let listener = self.listener
            let sink = BrowserReceiverSink(
                preferred: BrowserWindowFollowingTests.ceiling, sizing: sizing, nowMicros: { 1_000 },
                makeListener: { _ in listener })
            let connected = try await sink.connect(
                to: DiscoveredPeer(id: "browser-receiver", name: "浏览器", sinkID: sink.id), env: env)
            session = try XCTUnwrap(connected as? BrowserMultiViewerSession)
            let (sizes, changes) = (self.sizes, session.formatChanges)
            Task {
                for await format in changes { sizes.add(format) }
                sizes.finish()
            }
            try await waitUntil("拿到一开始的格式") { sizes.all == ["1920x1080"] }
        }

        /// 一个观众连上来；`window` 是它在第一条消息里带的窗口（CSS 像素、设备像素比），nil 是不带的老页面。
        func join(
            _ name: String, window: (width: Int, height: Int, pixelRatio: Double)?
        ) async throws -> (browser: VirtualCarBrowser, channel: InMemoryBrowserChannel) {
            let before = session.viewerCount
            let channel = listener.connectViewer()
            let browser = VirtualCarBrowser(channel: channel, viewerID: name)
            await browser.start()
            let session = self.session
            try await waitUntil("\(name) 登记上") { session.viewerCount == before + 1 }
            await browser.sendReady(window: window)
            try await waitUntil("\(name) 收到 format") { await browser.formatCodec != nil }
            return (browser, channel)
        }

        /// 走一段时间，并等到点的事情做完。
        func advance(_ milliseconds: Int64) async throws {
            clock.advance(by: .milliseconds(milliseconds))
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        /// 最近一条消息已经被会话处理了（靠紧跟着发的一个 ping 的回应来确认，不靠睡）。
        func processed(_ browser: VirtualCarBrowser) async throws {
            let before = await browser.pongCount
            await browser.sendPing(t0: 1)
            try await waitUntil("前面那条消息处理完") { await browser.pongCount > before }
        }
    }

    func testFixedSizingIgnoresTheWindow() async throws {
        let rig = try await Rig(sizing: .fixed)
        let viewer = try await rig.join("v1", window: (954, 672, 1))
        await viewer.browser.sendReport(windowWidth: 640, windowHeight: 360)
        try await rig.processed(viewer.browser)
        try await rig.advance(5000)
        XCTAssertEqual(rig.sizes.all, ["1920x1080"], "没开「跟着窗口走」：尺寸不动")
        XCTAssertEqual(rig.clock.pendingCount, 0)
        await rig.session.teardown()
    }

    /// 第一个观众在第一条消息里就带着窗口：不等，当场按它定尺寸；之后来的观众拿到的就是新尺寸。
    func testTheFirstWindowIsAppliedAtOnce() async throws {
        let rig = try await Rig()
        _ = try await rig.join("v1", window: (1280, 800, 1))
        let sizes = rig.sizes
        try await waitUntil("当场改成窗口的尺寸（时钟没走）") { sizes.all == ["1920x1080", "1280x800"] }
        XCTAssertEqual(rig.session.negotiated.width, 1280)
        XCTAssertEqual(rig.session.negotiated.height, 800)
        XCTAssertEqual(rig.session.negotiated.fps, 30, "帧率、编码照旧")
        XCTAssertEqual(rig.clock.pendingCount, 0, "不留闹钟")

        let second = try await rig.join("v2", window: (640, 360, 1))
        let (width, height) = (await second.browser.formatWidth, await second.browser.formatHeight)
        XCTAssertEqual([width, height], [1280, 800], "后来的观众被告知的是现在的尺寸")
        await rig.session.teardown()
    }

    /// 设备像素比算在内；比上限大的窗口缩进上限里（和一开始的尺寸一样，就不用改）。
    func testPixelRatioAndCeiling() async throws {
        let rig = try await Rig()
        let viewer = try await rig.join("v1", window: (640, 400, 2))
        let sizes = rig.sizes
        try await waitUntil("640×400、像素比 2 的窗口是 1280×800 个屏幕像素") { sizes.all.last == "1280x800" }

        await viewer.browser.sendReport(windowWidth: 2560, windowHeight: 1440, pixelRatio: 2)
        try await rig.processed(viewer.browser)
        try await rig.advance(1000)
        try await waitUntil("比上限大的窗口：缩进上限里") { sizes.all == ["1920x1080", "1280x800", "1920x1080"] }
        await rig.session.teardown()
    }

    /// 窗口变了：稳定满一秒才改，差一毫秒都不改。
    func testALaterChangeWaitsUntilItHasBeenStableForASecond() async throws {
        let rig = try await Rig()
        let viewer = try await rig.join("v1", window: (1280, 800, 1))
        let sizes = rig.sizes
        try await waitUntil("先按第一个窗口定") { sizes.all.count == 2 }

        await viewer.browser.sendReport(windowWidth: 954, windowHeight: 672)
        try await rig.processed(viewer.browser)
        XCTAssertEqual(rig.clock.pendingCount, 1, "在等它稳定")
        try await rig.advance(999)
        XCTAssertEqual(sizes.all.count, 2, "还差一毫秒：不改")
        try await rig.advance(1)
        try await waitUntil("满一秒：改") { sizes.all == ["1920x1080", "1280x800", "954x672"] }
        XCTAssertEqual(rig.clock.pendingCount, 0)
        await rig.session.teardown()
    }

    /// 在等的那个尺寸又被报了一遍（页面每两秒例行自报一次，窗口停下时还会补报一次）：不重新计时。
    func testReportingTheSameWindowAgainDoesNotRestartTheWait() async throws {
        let rig = try await Rig()
        let viewer = try await rig.join("v1", window: (1280, 800, 1))
        let sizes = rig.sizes
        try await waitUntil("先按第一个窗口定") { sizes.all.count == 2 }

        await viewer.browser.sendReport(windowWidth: 954, windowHeight: 672)
        try await rig.processed(viewer.browser)
        try await rig.advance(600)
        await viewer.browser.sendReport(windowWidth: 954, windowHeight: 672)
        try await rig.processed(viewer.browser)
        XCTAssertEqual(rig.clock.pendingDelays, [.milliseconds(400)], "还是原来那个闹钟，没有从头再等一秒")
        try await rig.advance(400)
        try await waitUntil("从第一次报算起满一秒：改") { sizes.all == ["1920x1080", "1280x800", "954x672"] }
        XCTAssertEqual(rig.clock.pendingCount, 0)
        await rig.session.teardown()
    }

    /// 等着的那个闹钟到点了、回调正要跑，同一刻窗口又变了（闹钟撤得晚了一步）：晚到的那一下不能把旧尺寸报出去。
    func testATimerFiringJustAfterItWasReplacedDoesNotApplyTheOldSize() async throws {
        let clock = HandFiredClock()
        let rig = try await Rig(timeSource: clock)
        let viewer = try await rig.join("v1", window: (1280, 800, 1))
        let sizes = rig.sizes
        try await waitUntil("先按第一个窗口定") { sizes.all.count == 2 }
        XCTAssertEqual(clock.count, 0, "第一次不等")

        await viewer.browser.sendReport(windowWidth: 954, windowHeight: 672)
        try await waitUntil("开始等 954×672 稳定") { clock.count == 1 }
        await viewer.browser.sendReport(windowWidth: 640, windowHeight: 360)
        try await waitUntil("改等 640×360") { clock.count == 2 }

        clock.fire(0)  // 等 954×672 的那个闹钟：已经被换掉了，却还是到点了
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(sizes.all, ["1920x1080", "1280x800"], "等的已经不是它：旧尺寸不该报出来")

        clock.fire(1)
        try await waitUntil("新的那个到点：改") { sizes.all == ["1920x1080", "1280x800", "640x360"] }
        clock.fire(1)  // 同一个闹钟再响一次：已经办过了
        clock.fire(0)
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(sizes.all, ["1920x1080", "1280x800", "640x360"], "办过的不重复报")

        // 拆了之后才到点的闹钟：什么都不做。
        await viewer.browser.sendReport(windowWidth: 954, windowHeight: 672)
        try await waitUntil("又在等") { clock.count == 3 }
        await rig.session.teardown()
        clock.fire(2)
        try await waitUntil("格式的订阅结束") { sizes.isFinished }
        XCTAssertEqual(sizes.all, ["1920x1080", "1280x800", "640x360"], "拆了之后不再改")
    }

    /// 拖动窗口：一路在变，只在停下来一秒之后改一次，中间的尺寸一个都不报。
    func testDraggingTheWindowChangesTheSizeOnceAfterItStops() async throws {
        let rig = try await Rig()
        let viewer = try await rig.join("v1", window: (1280, 800, 1))
        let sizes = rig.sizes
        try await waitUntil("先按第一个窗口定") { sizes.all.count == 2 }

        for window in [(1000, 700), (800, 600), (700, 500), (600, 400)] {
            await viewer.browser.sendReport(windowWidth: window.0, windowHeight: window.1)
            try await rig.processed(viewer.browser)
            try await rig.advance(300)
        }
        XCTAssertEqual(sizes.all.count, 2, "还在拖：不改")
        XCTAssertEqual(rig.clock.pendingCount, 1, "只留着最后那个尺寸的闹钟")
        try await rig.advance(699)
        XCTAssertEqual(sizes.all.count, 2, "停下来还不到一秒")
        try await rig.advance(1)
        try await waitUntil("停满一秒：改成最后的尺寸") { sizes.all == ["1920x1080", "1280x800", "600x400"] }
        await rig.session.teardown()
    }

    /// 差不到两成的变化不改；变了又变回来（还没到一秒）也不改。
    func testSmallOrRevertedChangesDoNothing() async throws {
        let rig = try await Rig()
        let viewer = try await rig.join("v1", window: (1280, 800, 1))
        let sizes = rig.sizes
        try await waitUntil("先按第一个窗口定") { sizes.all.count == 2 }

        await viewer.browser.sendReport(windowWidth: 1400, windowHeight: 900)
        try await rig.processed(viewer.browser)
        XCTAssertEqual(rig.clock.pendingCount, 0, "宽高都差不到两成：连等都不等")
        try await rig.advance(3000)
        XCTAssertEqual(sizes.all.count, 2)

        await viewer.browser.sendReport(windowWidth: 640, windowHeight: 400)
        try await rig.processed(viewer.browser)
        XCTAssertEqual(rig.clock.pendingCount, 1)
        try await rig.advance(500)
        await viewer.browser.sendReport(windowWidth: 1300, windowHeight: 810)
        try await rig.processed(viewer.browser)
        XCTAssertEqual(rig.clock.pendingCount, 0, "变回现在的尺寸附近：不等了")
        try await rig.advance(3000)
        XCTAssertEqual(sizes.all, ["1920x1080", "1280x800"])
        await rig.session.teardown()
    }

    /// 两个观众：按大的那个定；大的走了，过一秒按剩下的定；都走了维持现状。
    func testTheLargestOnlineWindowDecides() async throws {
        let rig = try await Rig()
        let small = try await rig.join("small", window: (640, 360, 1))
        let sizes = rig.sizes
        try await waitUntil("先按第一个观众定") { sizes.all == ["1920x1080", "640x360"] }

        let large = try await rig.join("large", window: (1600, 900, 1))
        try await rig.processed(large.browser)
        XCTAssertEqual(sizes.all.count, 2, "不是第一个窗口了：要等稳定")
        try await rig.advance(1000)
        try await waitUntil("按大的那个定") { sizes.all.last == "1600x900" }

        await small.browser.sendReport(windowWidth: 700, windowHeight: 400)
        try await rig.processed(small.browser)
        try await rig.advance(2000)
        XCTAssertEqual(sizes.all.last, "1600x900", "小的那个怎么变都不影响")

        large.channel.disconnect()
        let session = rig.session
        try await waitUntil("大的走了") { session.viewerCount == 1 }
        let clock = rig.clock
        try await waitUntil("开始等剩下那个的尺寸稳定") { clock.pendingCount == 1 }
        try await rig.advance(1000)
        try await waitUntil("按剩下的那个定") { sizes.all.last == "700x400" }

        small.channel.disconnect()
        try await waitUntil("都走了") { session.viewerCount == 0 }
        try await rig.advance(3000)
        XCTAssertEqual(sizes.all, ["1920x1080", "640x360", "1600x900", "700x400"], "没有观众：维持现状")
        XCTAssertEqual(rig.clock.pendingCount, 0)
        await rig.session.teardown()
    }

    /// 不带窗口大小的老页面：尺寸不动；它后来报了，才按它定。
    func testAPageThatDoesNotReportItsWindowChangesNothing() async throws {
        let rig = try await Rig()
        let viewer = try await rig.join("old", window: nil)
        try await rig.processed(viewer.browser)
        try await rig.advance(3000)
        XCTAssertEqual(rig.sizes.all, ["1920x1080"])

        await viewer.browser.sendReport(windowWidth: 954, windowHeight: 672)
        let sizes = rig.sizes
        try await waitUntil("第一次知道窗口：当场改") { sizes.all == ["1920x1080", "954x672"] }
        await rig.session.teardown()
    }

    /// 拆会话：在等的不等了，闹钟撤掉，格式的订阅结束。
    func testTeardownCancelsAPendingChange() async throws {
        let rig = try await Rig()
        let viewer = try await rig.join("v1", window: (1280, 800, 1))
        let sizes = rig.sizes
        try await waitUntil("先按第一个窗口定") { sizes.all.count == 2 }
        await viewer.browser.sendReport(windowWidth: 640, windowHeight: 400)
        try await rig.processed(viewer.browser)
        XCTAssertEqual(rig.clock.pendingCount, 1)

        await rig.session.teardown()
        XCTAssertEqual(rig.clock.pendingCount, 0, "闹钟撤掉")
        try await waitUntil("格式的订阅结束") { sizes.isFinished }
        try await rig.advance(3000)
        XCTAssertEqual(sizes.all, ["1920x1080", "1280x800"], "拆了之后不再改")
    }

    /// 拆会话的时候观众一个个走。走了大的、剩下小的，不能因此又去等「按小的改」：会话已经拆了，
    /// 那个闹钟再没人撤。（谁先走说不准，所以放 5 个小的、跑几轮：大的不是最后一个走的时候才撞得上。）
    func testViewersLeavingDuringTeardownDoNotStartANewWait() async throws {
        for round in 0..<4 {
            let rig = try await Rig()
            _ = try await rig.join("大", window: (1280, 800, 1))
            for index in 0..<5 { _ = try await rig.join("小\(index)", window: (640, 360, 1)) }
            let (sizes, session, clock) = (rig.sizes, rig.session, rig.clock)
            try await waitUntil("按大的定") { sizes.all == ["1920x1080", "1280x800"] }
            XCTAssertEqual(clock.pendingCount, 0)

            await session.teardown()
            try await waitUntil("观众都走了") { session.viewerCount == 0 }
            // 观众从名单上拿掉之后紧接着才重新算尺寸：再看一小会儿，确认没有闹钟冒出来。
            for _ in 0..<25 {
                XCTAssertEqual(clock.pendingCount, 0, "第 \(round) 轮：拆完之后冒出一个闹钟")
                try await Task.sleep(nanoseconds: 2_000_000)
            }
            XCTAssertEqual(sizes.all, ["1920x1080", "1280x800"], "第 \(round) 轮：拆了之后不再改")
        }
    }
}
