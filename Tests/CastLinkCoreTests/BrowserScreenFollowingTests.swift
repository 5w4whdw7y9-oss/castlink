import CastLinkCore
import CastLinkPorts
import Foundation
import XCTest

@testable import BrowserReceiver
@testable import Simulation

/// 浏览器接收端跟屏出流（`BrowserSizing.followsLeadViewer`）：仅跟随该听的那一位观众，
/// 其窗口是多少屏幕像素就经 `formatChanges` 报多少。换一次尺寸是上层把这条会话拆了重来一趟，
/// 所以这里一条用例常常要连着开几条会话——听谁的、上一次报了多少都得活过会话。
///
/// 用虚拟时钟一步一步核对「听谁的、什么时候报、报多少、收尾时对接收页怎么说」。上层（控制器）拿到报上来的
/// 像素之后规整、重来的那一段不在这里；真浏览器在 `Tools/browser-e2e`。
final class BrowserScreenFollowingTests: XCTestCase {
    private static let ceiling = NegotiatedFormat(
        width: 1920, height: 1080, fps: 30, videoCodec: .h264, hasAudio: false)

    private final class Sizes: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [String] = []
        func add(_ format: NegotiatedFormat) {
            lock.withLock { seen.append("\(format.width)x\(format.height)") }
        }
        var all: [String] { lock.withLock { seen } }
    }

    /// 每条会话一个监听口（会话收尾会把它关掉），按连的先后发出去。
    private final class Listeners: @unchecked Sendable {
        private let lock = NSLock()
        private var made: [InMemoryBrowserListener] = []
        func next() -> InMemoryBrowserListener {
            let listener = InMemoryBrowserListener()
            lock.withLock { made.append(listener) }
            return listener
        }
        var latest: InMemoryBrowserListener? { lock.withLock { made.last } }
    }

    /// 一条会话，和它先后报出的尺寸（第一个是一开始的）。
    private struct Cast {
        let session: BrowserMultiViewerSession
        let listener: InMemoryBrowserListener
        let sizes: Sizes
    }

    private typealias Viewer = (browser: VirtualCarBrowser, channel: InMemoryBrowserChannel)

    private final class Rig: @unchecked Sendable {
        let clock = VirtualClock()
        let notes = RecordingNotes()
        private let listeners = Listeners()
        let sink: BrowserReceiverSink
        private let env: RuntimeEnv

        init(sizing: BrowserSizing = .followsLeadViewer()) {
            env = RuntimeEnv(
                clock: clock, random: DeterministicRandom(), fabric: InMemoryFabric(), notes: notes)
            let listeners = self.listeners
            sink = BrowserReceiverSink(
                preferred: BrowserScreenFollowingTests.ceiling, sizing: sizing, nowMicros: { 1_000 },
                makeListener: { _ in listeners.next() })
        }

        /// 开一条会话。`from` 给的是上层让它从多大起步（`adoptingPictureSize`）；不给就从配置的尺寸起步。
        func open(from start: (width: Int, height: Int)? = nil) async throws -> Cast {
            var sink: any ProjectionSink = self.sink
            if let start {
                sink = self.sink.adoptingPictureSize(width: start.width, height: start.height)
            }
            let connected = try await sink.connect(
                to: DiscoveredPeer(id: "browser-receiver", name: "浏览器", sinkID: sink.id), env: env)
            let session = try XCTUnwrap(connected as? BrowserMultiViewerSession)
            let listener = try XCTUnwrap(listeners.latest)
            let (sizes, changes) = (Sizes(), session.formatChanges)
            Task { for await format in changes { sizes.add(format) } }
            let first = start.map { "\($0.width)x\($0.height)" } ?? "1920x1080"
            try await waitUntil("拿到一开始的格式") { sizes.all == [first] }
            return Cast(session: session, listener: listener, sizes: sizes)
        }

        /// 一个观众连上来。`window` 是它在第一条消息里带的窗口（CSS 像素、设备像素比）；`follows` 为 false 是
        /// 页面地址带 `follow=0` 的。
        func join(
            _ cast: Cast, _ name: String, window: (width: Int, height: Int, pixelRatio: Double),
            follows: Bool = true
        ) async throws -> Viewer {
            let before = cast.session.viewerCount
            let channel = cast.listener.connectViewer()
            let browser = VirtualCarBrowser(channel: channel, viewerID: name)
            await browser.start()
            let session = cast.session
            try await waitUntil("\(name) 登记上") { session.viewerCount == before + 1 }
            await browser.sendReady(window: window, follows: follows)
            try await waitUntil("\(name) 收到 format") { await browser.formatCodec != nil }
            try await processed(browser)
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

        /// 窗口变了：页面马上再报一次。
        func resize(_ viewer: Viewer, to width: Int, _ height: Int) async throws {
            await viewer.browser.sendReport(windowWidth: width, windowHeight: height)
            try await processed(viewer.browser)
        }

        /// 一位观众走了。
        func leave(_ viewer: Viewer, _ cast: Cast) async throws {
            let before = cast.session.viewerCount
            viewer.channel.disconnect()
            let session = cast.session
            try await waitUntil("它走了") { session.viewerCount == before - 1 }
        }

        func castBegins() { sink.castBegins() }

        /// 收尾，返回这位观众被告知的词。
        func end(_ cast: Cast, heardBy viewer: Viewer) async throws -> String? {
            await cast.session.teardown()
            try await waitUntil("收到告别") { await viewer.browser.endCode != nil }
            return await viewer.browser.endCode
        }
    }

    /// 自带参数集的关键帧（x264 形态）：接收端认它是一帧画面。
    private func keyframe() -> MediaFrame {
        let units: [[UInt8]] = [
            [
                0x67, 0x42, 0xC0, 0x0A, 0xD9, 0x04, 0x7B, 0x01, 0x10, 0x00, 0x00, 0x03, 0x00, 0x10, 0x00,
                0x00, 0x03, 0x03, 0xC0, 0xF1, 0x22, 0x64, 0x80,
            ],
            [0x68, 0xCB, 0x83, 0xCB, 0x20],
            [0x65, 0x88, 0x84, 0x21, 0xA0],
        ]
        let annexB = units.reduce(Data()) { $0 + Data([0, 0, 0, 1]) + Data($1) }
        return .video(VideoFrame(codec: .h264, annexB: annexB, ptsNanos: 1_000_000, keyframe: true))
    }

    // MARK: - 报多少

    /// 头一位观众的窗口：不等，当场报。各边取偶数；带小数的设备像素比照屏幕像素算。
    func testTheFirstViewersScreenIsAskedForAtOnce() async throws {
        let rig = Rig()
        let cast = try await rig.open()
        _ = try await rig.join(cast, "car", window: (1707, 960, 1))
        let sizes = cast.sizes
        try await waitUntil("当场报，取偶数") { sizes.all == ["1920x1080", "1706x960"] }
        XCTAssertEqual(rig.clock.pendingCount, 0, "没有在等的事")

        let asked = try XCTUnwrap(rig.notes.notes(about: "browser.sizing.asked").first)
        XCTAssertEqual(
            asked.fields.map { "\($0.name)=\($0.value)" },
            ["viewer=1", "pixels=1706x960", "window=1707x960", "was=1920x1080", "first=1", "lead=first"])
        await cast.session.teardown()

        // 设备像素比 1.5：854×480 个 CSS 像素是 1281×720 个屏幕像素。
        let other = Rig()
        let second = try await other.open()
        _ = try await other.join(second, "car", window: (854, 480, 1.5))
        let later = second.sizes
        try await waitUntil("按屏幕像素算") { later.all == ["1920x1080", "1280x720"] }
        await second.session.teardown()
    }

    /// 各边各自封在上限以内，不保比例：比上限大的屏拿到上限；只有一边超的只封那一边。
    func testEachSideIsCappedOnItsOwn() async throws {
        let rig = Rig()
        let cast = try await rig.open()
        let car = try await rig.join(cast, "car", window: (2560, 1440, 1))
        try await rig.advance(5000)
        XCTAssertEqual(cast.sizes.all, ["1920x1080"], "比上限大：就是现在的尺寸，不用报")
        XCTAssertTrue(rig.notes.notes(about: "browser.sizing.asked").isEmpty)

        try await rig.resize(car, to: 1600, 1200)
        try await rig.advance(2500)
        let sizes = cast.sizes
        try await waitUntil("高超了只封高") { sizes.all == ["1920x1080", "1600x1080"] }
        await cast.session.teardown()
    }

    /// 竖着的窗口报出去还是竖的（拿横竖对调的上限去封）：上层看得出来，它不为竖窗口重来。
    func testAPortraitWindowIsReportedAsPortrait() async throws {
        let rig = Rig()
        let cast = try await rig.open()
        _ = try await rig.join(cast, "phone", window: (1179, 2556, 1))
        let sizes = cast.sizes
        try await waitUntil("竖的") { sizes.all == ["1920x1080", "1080x1920"] }
        await cast.session.teardown()
    }

    // MARK: - 什么时候报

    /// 窗口和现在的画面一样大：什么都不报。之后变了：稳定 2.5 秒才报；中间又变，从头等；变回去就不报了。
    func testLaterChangesWaitUntilTheyAreSteady() async throws {
        let rig = Rig()
        let cast = try await rig.open()
        let car = try await rig.join(cast, "car", window: (1920, 1080, 1))
        XCTAssertEqual(cast.sizes.all, ["1920x1080"])
        XCTAssertEqual(rig.clock.pendingCount, 0)

        try await rig.resize(car, to: 1600, 900)
        XCTAssertEqual(cast.sizes.all, ["1920x1080"], "不是头一次了：要等稳定")
        try await rig.advance(1500)
        try await rig.resize(car, to: 1500, 900)
        try await rig.advance(2400)
        XCTAssertEqual(cast.sizes.all, ["1920x1080"], "中间又变过：从变的那一刻重新等，2.4 秒还不到")
        try await rig.advance(100)
        let sizes = cast.sizes
        try await waitUntil("稳定了 2.5 秒") { sizes.all == ["1920x1080", "1500x900"] }

        // 变一下又变回去：不报。
        try await rig.advance(20_000)
        try await rig.resize(car, to: 1400, 800)
        try await rig.advance(1000)
        try await rig.resize(car, to: 1500, 900)
        try await rig.advance(20_000)
        XCTAssertEqual(cast.sizes.all, ["1920x1080", "1500x900"])
        XCTAssertEqual(rig.clock.pendingCount, 0, "没有留下闹钟")
        await cast.session.teardown()
    }

    /// 两次报之间至少隔 10 秒：拖窗口的人不会让画面一直黑着。
    func testTwoAsksAreAtLeastTenSecondsApart() async throws {
        let rig = Rig()
        let cast = try await rig.open()
        let car = try await rig.join(cast, "car", window: (1600, 900, 1))
        let sizes = cast.sizes
        try await waitUntil("头一次当场报") { sizes.all == ["1920x1080", "1600x900"] }

        try await rig.advance(1000)
        try await rig.resize(car, to: 1280, 720)
        try await rig.advance(8900)
        XCTAssertEqual(cast.sizes.all.count, 2, "稳定早就够了，离上一次报还不到 10 秒")
        try await rig.advance(100)
        try await waitUntil("满 10 秒") { sizes.all == ["1920x1080", "1600x900", "1280x720"] }
        await cast.session.teardown()
    }

    // MARK: - 听谁的

    /// 只是来看的观众（页面地址带 `follow=0`）先到也不算；真要听的那位一到，当场按它的报。
    func testAViewerThatOnlyWatchesNeverDecides() async throws {
        let rig = Rig()
        let cast = try await rig.open()
        let watcher = try await rig.join(cast, "watcher", window: (800, 480, 1), follows: false)
        try await rig.advance(20_000)
        XCTAssertEqual(cast.sizes.all, ["1920x1080"])

        _ = try await rig.join(cast, "car", window: (1600, 900, 1))
        let sizes = cast.sizes
        try await waitUntil("按车机的报") { sizes.all == ["1920x1080", "1600x900"] }
        try await rig.resize(watcher, to: 640, 360)
        try await rig.advance(20_000)
        XCTAssertEqual(cast.sizes.all.count, 2, "来看的那位怎么变都不影响")

        // 观众来来去去：走了的那位记着的编号要摘掉（不然长会话里每重连一次多留一条）。
        XCTAssertEqual(cast.session.trackedIdentityCount, 2)
        try await rig.leave(watcher, cast)
        let session = cast.session
        try await waitUntil("走了的那位摘掉了") { session.trackedIdentityCount == 1 }
        for round in 1...3 {
            let again = try await rig.join(cast, "watcher", window: (800, 480, 1), follows: false)
            XCTAssertEqual(cast.session.trackedIdentityCount, 2, "第 \(round) 回连上")
            try await rig.leave(again, cast)
            try await waitUntil("第 \(round) 回走了") { session.trackedIdentityCount == 1 }
        }
        await cast.session.teardown()
    }

    /// 听最先连上的那一位，后来的不管多大都不听。它走了：剩下的人里最早的过 2.5 秒接手（离上一次报也要够
    /// 10 秒）；这中间它回来了（同一个编号、新的连接），还听它。
    func testTheFirstOneDecidesAndTheNextOldestTakesOverOnlyAfterItStaysAway() async throws {
        let rig = Rig()
        let cast = try await rig.open()
        let car = try await rig.join(cast, "car", window: (1600, 900, 1))
        let sizes = cast.sizes
        try await waitUntil("按头一位的报") { sizes.all == ["1920x1080", "1600x900"] }
        let phone = try await rig.join(cast, "phone", window: (1280, 720, 1))
        _ = try await rig.join(cast, "tablet", window: (1024, 768, 1))
        try await rig.advance(20_000)
        XCTAssertEqual(cast.sizes.all.count, 2, "后来的不听")

        // 走了又马上回来：不换人。
        try await rig.leave(car, cast)
        try await rig.advance(2000)
        let back = try await rig.join(cast, "car", window: (1600, 900, 1))
        try await rig.advance(20_000)
        XCTAssertEqual(cast.sizes.all.count, 2, "回来了还听它，窗口没变就不报")
        XCTAssertEqual(rig.clock.pendingCount, 0)

        // 走了不回来：最早的那位（phone）接手。
        // 「它走了」（人数少了一位）不等于「等别人接手的那只 2.5 秒闹钟挂上了」。看到人数少了就拨钟的话，机器一忙
        // 钟拨在闹钟挂上之前，闹钟从拨过的时刻算起，下面再拨 100 毫秒它也不到点（快等模式下红过：等满 30 秒，
        // 钟上那只闹钟还剩 2.4 秒）。等它挂上再拨。
        let mark = rig.clock.scheduledCount
        try await rig.leave(back, cast)
        let armed = await rig.clock.newTimer(since: mark, lasting: .milliseconds(2500))
        XCTAssertTrue(armed, "头一位走了：等别人接手的那只 2.5 秒闹钟挂上了")
        try await rig.advance(2400)
        XCTAssertEqual(cast.sizes.all.count, 2, "还没等够")
        try await rig.advance(100)
        try await waitUntil("phone 接手") { sizes.all == ["1920x1080", "1600x900", "1280x720"] }
        let took = try XCTUnwrap(rig.notes.notes(about: "browser.sizing.asked").last)
        XCTAssertEqual(took.fields.first { $0.name == "lead" }?.value, "tookover")
        XCTAssertEqual(took.fields.first { $0.name == "viewer" }?.value, "2")

        // 原来那位这时候再回来，已经不是该听的了。
        _ = try await rig.join(cast, "car", window: (1600, 900, 1))
        try await rig.resize(phone, to: 1280, 720)
        try await rig.advance(30_000)
        XCTAssertEqual(cast.sizes.all.count, 3)
        await cast.session.teardown()
    }

    /// 会话拆了重来之后，各位重新连上的先后是乱的：别人先到也不换人，等上一次听的那位回来。
    /// 不记的话，两位观众的屏不一样大时会来回重来。它一直不回来，才轮到别人。
    func testAcrossSessionsTheSameViewerStillDecidesWhoeverReconnectsFirst() async throws {
        let rig = Rig()
        let first = try await rig.open()
        _ = try await rig.join(first, "car", window: (1600, 900, 1))
        let phone = try await rig.join(first, "phone", window: (1280, 720, 1))
        let sizes = first.sizes
        try await waitUntil("按车机的报") { sizes.all == ["1920x1080", "1600x900"] }
        let farewell = try await rig.end(first, heardBy: phone)
        XCTAssertEqual(farewell, "resizing")

        // 重来的那一趟：从 1600×900 起步，phone 先连上。
        rig.castBegins()
        let second = try await rig.open(from: (1600, 900))
        _ = try await rig.join(second, "phone", window: (1280, 720, 1))
        try await rig.advance(1000)
        XCTAssertEqual(second.sizes.all, ["1600x900"], "别人先到：不换人")
        _ = try await rig.join(second, "car", window: (1600, 900, 1))
        try await rig.advance(30_000)
        XCTAssertEqual(second.sizes.all, ["1600x900"], "车机回来了，窗口和画面一样大：什么都不报")
        XCTAssertEqual(rig.clock.pendingCount, 0)
        await second.session.teardown()

        // 再来一条，车机一直不回来：phone 等过 2.5 秒接手（离上一次报早就超过 10 秒了）。
        let third = try await rig.open(from: (1600, 900))
        _ = try await rig.join(third, "phone", window: (1280, 720, 1))
        try await rig.advance(2400)
        XCTAssertEqual(third.sizes.all, ["1600x900"])
        try await rig.advance(100)
        let later = third.sizes
        try await waitUntil("phone 接手") { later.all == ["1600x900", "1280x720"] }
        await third.session.teardown()
    }

    // MARK: - 同一个像素只报一次、告别的词

    /// 上层把报上来的像素规整成手机画得了的，可能差几个像素（1706×960 → 1704×960）。重来之后观众报回同一个
    /// 窗口：不再报——再报没有用，还会让收尾时误认成「为换尺寸而拆」。
    func testTheSamePixelsAreNotAskedForTwice() async throws {
        let rig = Rig()
        let first = try await rig.open()
        let car = try await rig.join(first, "car", window: (1707, 960, 1))
        let sizes = first.sizes
        try await waitUntil("报了") { sizes.all == ["1920x1080", "1706x960"] }
        let farewell = try await rig.end(first, heardBy: car)
        XCTAssertEqual(farewell, "resizing", "刚报出去就被收尾：是为换尺寸拆的")

        rig.castBegins()
        let second = try await rig.open(from: (1704, 960))
        let again = try await rig.join(second, "car", window: (1707, 960, 1))
        try await rig.advance(30_000)
        XCTAssertEqual(second.sizes.all, ["1704x960"], "同一个窗口：不再报")
        XCTAssertEqual(rig.notes.notes(about: "browser.sizing.asked").count, 1)
        // 过了这么久才收尾：是真的收场。前一条没出过画面，这一条也没有。
        let ending = try await rig.end(second, heardBy: again)
        XCTAssertEqual(ending, "not-started")

        // 新的一次投屏：从头记，同一个窗口又报一次（上层会把没变的压下）。
        rig.castBegins()
        let third = try await rig.open(from: (1704, 960))
        _ = try await rig.join(third, "car", window: (1707, 960, 1))
        let later = third.sizes
        try await waitUntil("新的一次投屏头一次知道窗口") { later.all == ["1704x960", "1706x960"] }
        await third.session.teardown()
    }

    /// 为换尺寸重来的那一趟不算新的一次投屏：重来之前出过画面，重来之后一帧没出就收场，仍然是「已停止」。
    /// 报出去 5 秒之后才收尾的，是普通收场。
    func testAResizeRestartIsNotANewCast() async throws {
        let rig = Rig()
        rig.castBegins()
        let first = try await rig.open()
        try await first.session.send(keyframe())
        let car = try await rig.join(first, "car", window: (1600, 900, 1))
        let sizes = first.sizes
        try await waitUntil("报了") { sizes.all == ["1920x1080", "1600x900"] }
        try await rig.advance(4900)
        let farewell = try await rig.end(first, heardBy: car)
        XCTAssertEqual(farewell, "resizing")
        let summary = try XCTUnwrap(rig.notes.notes(about: "browser.receiver.summary").last)
        XCTAssertEqual(summary.fields.first { $0.name == "farewell" }?.value, "resizing")

        rig.castBegins()
        let second = try await rig.open(from: (1600, 900))
        let again = try await rig.join(second, "car", window: (1600, 900, 1))
        let ending = try await rig.end(second, heardBy: again)
        XCTAssertEqual(ending, "stopped", "重来之前出过画面：不说「没能开始」")

        // 下一次投屏：从头记。报出去 5 秒多才收尾：普通收场，没出过画面就是「没能开始」。
        rig.castBegins()
        let third = try await rig.open(from: (1600, 900))
        let third1 = try await rig.join(third, "car", window: (1280, 720, 1))
        let later = third.sizes
        try await waitUntil("报了") { later.all == ["1600x900", "1280x720"] }
        try await rig.advance(5100)
        let last = try await rig.end(third, heardBy: third1)
        XCTAssertEqual(last, "not-started")
    }

    /// 为换尺寸拆了之后迟迟没有重来（那一拆其实是用户停的）：隔了 30 秒以上的下一声「开始了」算新的一次投屏。
    func testABeginLongAfterAResizeTeardownIsANewCast() async throws {
        let rig = Rig()
        rig.castBegins()
        let first = try await rig.open()
        try await first.session.send(keyframe())
        let car = try await rig.join(first, "car", window: (1600, 900, 1))
        let sizes = first.sizes
        try await waitUntil("报了") { sizes.all == ["1920x1080", "1600x900"] }
        let farewell = try await rig.end(first, heardBy: car)
        XCTAssertEqual(farewell, "resizing")

        try await rig.advance(31_000)
        rig.castBegins()
        let second = try await rig.open()
        let again = try await rig.join(second, "car", window: (1600, 900, 1))
        let later = second.sizes
        try await waitUntil("新的一次投屏：同一个窗口又报") { later.all == ["1920x1080", "1600x900"] }
        try await rig.advance(6000)
        let ending = try await rig.end(second, heardBy: again)
        XCTAssertEqual(ending, "not-started", "新的一次投屏没出过画面")
    }

    // MARK: - 从多大起步

    /// 上层指定起步的尺寸：会话一开始谈成的就是它；上限不变，之后观众的屏更大照样报得上去。
    /// 不合适的尺寸（奇数、不是正数、超过上限）等于没指定。
    func testTheSessionStartsFromThePictureSizeItIsToldToAdopt() async throws {
        let rig = Rig()
        let cast = try await rig.open(from: (1280, 720))
        XCTAssertEqual(cast.session.negotiated.width, 1280)
        XCTAssertEqual(cast.session.negotiated.height, 720)
        XCTAssertEqual(cast.session.negotiated.fps, 30)
        _ = try await rig.join(cast, "car", window: (2560, 1440, 1))
        let sizes = cast.sizes
        try await waitUntil("屏更大：报到上限") { sizes.all == ["1280x720", "1920x1080"] }
        await cast.session.teardown()

        let peer = DiscoveredPeer(id: "browser-receiver", name: "浏览器", sinkID: rig.sink.id)
        let env = RuntimeEnv(clock: rig.clock, random: DeterministicRandom(), fabric: InMemoryFabric())
        for (width, height) in [(1281, 720), (1280, 721), (0, 720), (1280, -2), (1922, 1080), (1920, 1082)] {
            let sink = rig.sink.adoptingPictureSize(width: width, height: height)
            let session = try await sink.connect(to: peer, env: env)
            XCTAssertEqual(session.negotiated.width, 1920, "\(width)x\(height)")
            XCTAssertEqual(session.negotiated.height, 1080, "\(width)x\(height)")
            await session.teardown()
        }

        // 先收紧上限、再指定起步：起步的不超过收紧后的上限才算数；指定了之后再收紧到放不下，就不要了。
        let limited = try XCTUnwrap(
            rig.sink.limitingResolution(maxWidth: 1280, maxHeight: 720) as? BrowserReceiverSink)
        let fits = try await limited.adoptingPictureSize(width: 1024, height: 576).connect(to: peer, env: env)
        XCTAssertEqual(fits.negotiated.width, 1024)
        await fits.teardown()
        let tooBig = try await limited.adoptingPictureSize(width: 1600, height: 900).connect(
            to: peer, env: env)
        XCTAssertEqual(tooBig.negotiated.width, 1280)
        await tooBig.teardown()
        let adopted = try XCTUnwrap(
            rig.sink.adoptingPictureSize(width: 1600, height: 900) as? BrowserReceiverSink)
        let shrunk = try await adopted.limitingResolution(maxWidth: 1280, maxHeight: 720).connect(
            to: peer, env: env)
        XCTAssertEqual(shrunk.negotiated.width, 1280)
        XCTAssertEqual(shrunk.negotiated.height, 720)
        await shrunk.teardown()
    }

    /// 没开跟屏出流（固定尺寸）：观众报什么都不动，收尾照旧说停止 / 没能开始；上层指定的起步尺寸也不认
    /// ——没有观众来纠正它，用户把分辨率上限调高之后会卡在以前记着的小尺寸上。
    func testFixedSizingNeitherAsksNorSaysResizingNorAdoptsASize() async throws {
        let rig = Rig(sizing: .fixed)
        let adopted = rig.sink.adoptingPictureSize(width: 1280, height: 720)
        let peer = DiscoveredPeer(id: "browser-receiver", name: "浏览器", sinkID: rig.sink.id)
        let env = RuntimeEnv(clock: rig.clock, random: DeterministicRandom(), fabric: InMemoryFabric())
        let fixed = try await adopted.connect(to: peer, env: env)
        XCTAssertEqual(fixed.negotiated.width, 1920)
        XCTAssertEqual(fixed.negotiated.height, 1080)
        await fixed.teardown()

        let cast = try await rig.open()
        let car = try await rig.join(cast, "car", window: (1600, 900, 1))
        try await rig.advance(20_000)
        XCTAssertEqual(cast.sizes.all, ["1920x1080"])
        XCTAssertEqual(rig.clock.pendingCount, 0)
        let farewell = try await rig.end(cast, heardBy: car)
        XCTAssertEqual(farewell, "not-started")
    }
}
