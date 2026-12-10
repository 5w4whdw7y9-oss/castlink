import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

/// 每个内容源收到的昼夜：按源分开、按先后记。`start` 返回之前收到的另数——车载界面的源那时收不了回注，
/// 送了就丢了。
private final class DayNightLog: @unchecked Sendable {
    private let lock = NSLock()
    private var bySource: [[Bool]] = []
    private var early = 0

    func newSource() -> Int {
        lock.withLock {
            bySource.append([])
            return bySource.count - 1
        }
    }

    func add(_ night: Bool, to index: Int, started: Bool) {
        lock.withLock {
            if started { bySource[index].append(night) } else { early += 1 }
        }
    }

    /// 第 `index` 个内容源（从 0 数）起来之后收到的昼夜。
    func received(by index: Int) -> [Bool] { lock.withLock { index < bySource.count ? bySource[index] : [] } }
    var sentBeforeStart: Int { lock.withLock { early } }
}

/// 包一层的内容源：收到的昼夜记在本子上，别的照里面那个（合成采集，听用例指挥）。
private final class WatchedSource: ProjectionSource, @unchecked Sendable {
    private let inner: TestScreenSource
    private let log: DayNightLog
    private let index: Int
    private let lock = NSLock()
    private var started = false

    init(_ inner: TestScreenSource, _ log: DayNightLog) {
        self.inner = inner
        self.log = log
        index = log.newSource()
    }

    var id: SourceID { inner.id }
    var capabilities: SourceCapabilities { inner.capabilities }

    func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
        let frames = try await inner.start(prefer: prefer, env: env)
        lock.withLock { started = true }
        return frames
    }

    func inject(_ event: InputEvent) async {
        if case .nightMode(let night) = event {
            log.add(night, to: index, started: lock.withLock { started })
        }
        await inner.inject(event)
    }

    func reformat(to format: NegotiatedFormat) async -> Bool { await inner.reformat(to: format) }
    func stop() async { await inner.stop() }
}

/// 车载界面的昼夜跟着谁：接收端报了就听接收端的，没报过用手机自己的深浅色
/// （`CastController.phoneAppearanceChanged(isDark:)`）。
/// 整条链路是真的：内容源 → 编排器 → 亿连宿 → 虚拟车机；车机的昼夜是它在业务口上真发的那一条。
final class CastControllerDayNightTests: XCTestCase {
    private func controller(_ world: World, _ log: DayNightLog) -> CastController {
        let captures = world.captures
        let watched = SourceOption(id: TestScreenSource.sourceID) {
            WatchedSource(captures.makeSource(), log)
        }
        return CastController(
            CastEnvironment(
                runtime: world.runtime, sinks: [world.sink], sources: [watched], store: world.store))
    }

    private func startCasting(_ controller: CastController, _ world: World) async throws {
        await controller.startDiscovery()
        world.announceCar()
        try await waitUntil("车机出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
        await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
        try await waitUntil("开始出画面") { isStreaming(await controller.snapshot) }
    }

    /// 车机报昼夜（业务口 `0x10200`，JSON `{night}`）。手机应答了才返回。
    private func report(night: Bool, from car: VirtualEasyConnCar) async throws {
        await car.sendC2P(0x10200, try JSONSerialization.data(withJSONObject: ["night": night]))
    }

    private func dayNightNotes(_ world: World) -> [[String?]] {
        world.notes.notes(about: "cast.daynight").map { [$0["n"], $0["from"], $0["night"]] }
    }

    /// 手机的深浅色变了，等它站稳（`CastController.appearanceSettleTime`）：拨钟到点。
    private func settle(_ world: World) {
        world.clock.advance(by: CastController.appearanceSettleTime)
    }

    /// 界面报过手机的深浅色：投屏一开始内容源就拿到它（等源起来之后才给）。之后手机变了跟着变——
    /// 变了之后等 1 秒没再变才算数，差 1 毫秒都不发。
    func testACastStartsWithThePhonesAppearanceAndFollowsItsChanges() async throws {
        let world = World()
        world.startCar()
        let log = DayNightLog()
        let controller = controller(world, log)
        // 头一次报的当场算数：App 一启动就可能自动连，不能等。
        await controller.phoneAppearanceChanged(isDark: true)
        try await startCasting(controller, world)
        try await waitUntil("内容源拿到了手机的深色") { log.received(by: 0) == [true] }
        XCTAssertEqual(log.sentBeforeStart, 0, "内容源起来之前没有送过")

        await controller.phoneAppearanceChanged(isDark: false)
        world.clock.advance(by: .milliseconds(999))
        // 值没变再报一遍（界面出现、回到前台时都会）：不重新计时，也不重发。
        await controller.phoneAppearanceChanged(isDark: false)
        XCTAssertEqual(log.received(by: 0), [true], "还差 1 毫秒：没发")
        world.clock.advance(by: .milliseconds(1))
        try await waitUntil("手机换成浅色满 1 秒，内容源跟着") { log.received(by: 0) == [true, false] }

        await controller.phoneAppearanceChanged(isDark: true)
        settle(world)
        try await waitUntil("再换回深色") { log.received(by: 0) == [true, false, true] }
        XCTAssertEqual(
            dayNightNotes(world), [["1", "phone", "1"], ["1", "phone", "0"], ["1", "phone", "1"]])
        await controller.stopCasting()
    }

    /// 深浅色变了一下马上又变回来（App 退到后台时系统给两种外观各截一张图，界面读到的就是这样两下）：
    /// 当没变过，车载界面一条都收不到。隔了半秒才变回来的也一样——等的是「1 秒没再变」。
    func testAnAppearanceThatFlipsAndComesStraightBackIsNotForwarded() async throws {
        let world = World()
        world.startCar()
        let log = DayNightLog()
        let controller = controller(world, log)
        await controller.phoneAppearanceChanged(isDark: true)
        try await startCasting(controller, world)
        try await waitUntil("内容源拿到了手机的深色") { log.received(by: 0) == [true] }

        // 钟上挂着的定时器：变了的那一下多一个（等它站稳），变回来的那一下撤掉、也不另起一个。
        // 光看内容源收到了什么不够——多出来的那一条到得晚的话，下面核对的时候它还没到。
        let idle = world.clock.pendingDelays
        await controller.phoneAppearanceChanged(isDark: false)
        XCTAssertEqual(
            world.clock.pendingDelays, (idle + [CastController.appearanceSettleTime]).sorted(), "正等它站稳")
        await controller.phoneAppearanceChanged(isDark: true)
        XCTAssertEqual(world.clock.pendingDelays, idle, "变回来了：那一次的计时撤掉了，也没有另起一个")
        world.clock.advance(by: .seconds(5))

        await controller.phoneAppearanceChanged(isDark: false)
        world.clock.advance(by: .milliseconds(500))
        await controller.phoneAppearanceChanged(isDark: true)
        world.clock.advance(by: .seconds(5))

        // 真的变了、站稳了的那一次照常到；它前面没有夹着刚才那几下。
        await controller.phoneAppearanceChanged(isDark: false)
        settle(world)
        try await waitUntil("真变了的那一次到了") { log.received(by: 0).count >= 2 }
        XCTAssertEqual(log.received(by: 0), [true, false])
        XCTAssertEqual(dayNightNotes(world), [["1", "phone", "1"], ["1", "phone", "0"]])
        await controller.stopCasting()
    }

    /// 深浅色还没站稳的时候投屏开始了：这一次先按原来的值开始，站稳之后照常跟上。
    func testAChangeStillSettlingWhenACastStartsReachesItOnceSettled() async throws {
        let world = World()
        world.startCar()
        let log = DayNightLog()
        let controller = controller(world, log)
        await controller.phoneAppearanceChanged(isDark: true)
        await controller.phoneAppearanceChanged(isDark: false)
        try await startCasting(controller, world)
        try await waitUntil("先按原来的深色开始") { log.received(by: 0) == [true] }
        settle(world)
        try await waitUntil("站稳之后换成浅色") { log.received(by: 0) == [true, false] }
        await controller.stopCasting()
    }

    /// 界面从没报过、接收端也没报：什么都不送，和以前一样。接收端报了，原样送到。
    func testNothingIsSentUntilSomeoneReports() async throws {
        let world = World()
        let car = world.startCar()
        let log = DayNightLog()
        let controller = controller(world, log)
        try await startCasting(controller, world)
        try await world.emitFrame(0)
        try await waitUntil("第一帧到了车机") { await car.recorder.videoCount() == 1 }
        XCTAssertEqual(log.received(by: 0), [])
        XCTAssertEqual(dayNightNotes(world), [])

        try await report(night: true, from: car)
        try await waitUntil("车机报的夜间到了内容源") { log.received(by: 0) == [true] }
        XCTAssertEqual(dayNightNotes(world), [["1", "receiver", "1"]])
        await controller.stopCasting()
    }

    /// 接收端报过昼夜之后听它的：手机再怎么变都不转给内容源；车机自己再报的照送。
    func testOnceTheReceiverHasReportedItIsTheOneListenedTo() async throws {
        let world = World()
        let car = world.startCar()
        let log = DayNightLog()
        let controller = controller(world, log)
        await controller.phoneAppearanceChanged(isDark: true)
        try await startCasting(controller, world)
        try await waitUntil("先是手机的深色") { log.received(by: 0) == [true] }

        try await report(night: false, from: car)
        try await waitUntil("车机报了白天") { log.received(by: 0) == [true, false] }
        // 手机变成浅色、站稳，又变回深色、站稳：两次都到了控制器，都不该转给内容源。
        await controller.phoneAppearanceChanged(isDark: false)
        settle(world)
        await controller.phoneAppearanceChanged(isDark: true)
        settle(world)
        try await report(night: false, from: car)
        try await waitUntil("车机又报了一次") { log.received(by: 0).count >= 3 }
        XCTAssertEqual(log.received(by: 0), [true, false, false], "中间没有手机的那个「深色」")
        XCTAssertEqual(dayNightNotes(world), [["1", "phone", "1"], ["1", "receiver", "0"]])
        await controller.stopCasting()
    }

    /// 车机换了布局、内容源换不了尺寸，控制器重新开始的那一次：还是同一遍投屏，车机报过的昼夜带给新的
    /// 内容源，手机的照旧不算数。
    func testARestartForANewSizeKeepsWhatTheReceiverReported() async throws {
        let world = World(reformats: false)
        let car = world.startCar()
        let log = DayNightLog()
        let controller = controller(world, log)
        await controller.phoneAppearanceChanged(isDark: false)
        try await startCasting(controller, world)
        try await report(night: true, from: car)
        try await waitUntil("车机报的夜间到了第一个内容源") { log.received(by: 0) == [false, true] }
        try await world.emitFrame(0)
        try await waitUntil("第一帧到了车机") { await car.recorder.videoCount() == 1 }

        // 车机换了尺寸、内容源跟不上：控制器停了重来，再去连同一台车机要等满冷却。
        let resized = world.clock.scheduledCount
        await car.reconfigure(width: 2348, height: 816)
        await world.passTheInviteCooldown(since: resized)
        try await waitUntil("按新尺寸重新开始，新的内容源一起来就是夜间") {
            world.captures.count == 2 && log.received(by: 1) == [true]
        }
        try await waitUntil("重新开始的这一次出画面了") { isStreaming(await controller.snapshot) }
        // 手机变成深色、站稳，又变回浅色、站稳：都不该转给新的内容源。
        await controller.phoneAppearanceChanged(isDark: true)
        settle(world)
        await controller.phoneAppearanceChanged(isDark: false)
        settle(world)
        try await report(night: true, from: car)
        try await waitUntil("车机又报了一次") { log.received(by: 1).count >= 2 }
        XCTAssertEqual(log.received(by: 1), [true, true], "中间没有手机的那个「浅色」")
        XCTAssertEqual(log.sentBeforeStart, 0)
        XCTAssertEqual(
            dayNightNotes(world), [["1", "phone", "0"], ["1", "receiver", "1"], ["2", "receiver", "1"]])
        await controller.stopCasting()
    }

    /// 用户停了再投：是新的一遍，上一遍里车机报过什么不带过来——从手机的深浅色重新开始。
    func testANewCastStartsFromThePhoneAgain() async throws {
        let world = World()
        let car = world.startCar()
        let log = DayNightLog()
        let controller = controller(world, log)
        await controller.phoneAppearanceChanged(isDark: true)
        try await startCasting(controller, world)
        try await report(night: false, from: car)
        try await waitUntil("车机报的白天到了") { log.received(by: 0) == [true, false] }
        await controller.stopCasting()

        let row = try unwrap(await controller.snapshot.receivers.rows.first)
        let again = world.clock.scheduledCount
        await controller.cast(to: row)
        await world.passTheInviteCooldown(since: again)
        try await waitUntil("第二次投屏从手机的深色开始，不是上一遍车机报的白天") {
            world.captures.count == 2 && log.received(by: 1) == [true]
        }
        XCTAssertEqual(log.received(by: 0), [true, false], "停掉的那个内容源没有再收到什么")
        await controller.stopCasting()
    }

    /// 没在投的时候手机的深浅色变了：记着，之后开始的投屏跟的是新的。
    func testAChangeWhileNothingIsCastIsWhatTheNextCastFollows() async throws {
        let world = World()
        world.startCar()
        let log = DayNightLog()
        let controller = controller(world, log)
        await controller.phoneAppearanceChanged(isDark: false)
        await controller.phoneAppearanceChanged(isDark: true)
        settle(world)
        try await startCasting(controller, world)
        // 到点的那一下是另一个任务送进控制器的，和「开始投屏」谁先到说不准：先到的话一开始就是深色，
        // 后到的话先按浅色开始、紧接着换成深色。两种都对，落定的都是深色。
        try await waitUntil("落定在手机现在的深色上") { log.received(by: 0).last == true }
        let received = log.received(by: 0)
        XCTAssertTrue(received == [true] || received == [false, true], "\(received)")
        await controller.stopCasting()
    }

    /// 造内容源的 `SourceRequest.startsInNightMode` 在开投前就带齐当前昼夜初值：
    /// 深色开投为 true；车机报过夜间后因换布局重来时，新源请求同样带 true（不回退到手机浅色）。
    func testSourceRequestCarriesInitialNightModeForDarkLaunchAndFormatRestart() async throws {
        final class RequestRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var values: [Bool] = []
            func record(_ night: Bool) { lock.withLock { values.append(night) } }
            var all: [Bool] { lock.withLock { values } }
        }

        let world = World(reformats: false)
        let car = world.startCar()
        let log = DayNightLog()
        let recorder = RequestRecorder()
        let captures = world.captures
        let watched = SourceOption(id: TestScreenSource.sourceID) { request in
            recorder.record(request.startsInNightMode)
            return WatchedSource(captures.makeSource(), log)
        }
        let controller = CastController(
            CastEnvironment(
                runtime: world.runtime, sinks: [world.sink], sources: [watched], store: world.store))

        // 1. 深色模式下开投：首次请求带 true。
        await controller.phoneAppearanceChanged(isDark: true)
        try await startCasting(controller, world)
        XCTAssertEqual(recorder.all, [true])
        try await waitUntil("首次投屏内容源收到深色") { log.received(by: 0) == [true] }

        // 2. 趁首次投屏仍在播时切回浅色并等到内容源收到（确认异步 `appearanceSettled` 已把 `phoneIsDark` 落盘为 false，
        //    避免闲置态 `settle` 与紧接着的 `cast(to:)` 在控制器 actor 上抢跑），再停掉并新开一趟：
        //    第二次请求带 false；车机报夜间后换布局重来，第三次请求带 true（承接车机报过的夜间，不回退到手机浅色）。
        await controller.phoneAppearanceChanged(isDark: false)
        settle(world)
        try await waitUntil("切回浅色站稳并到达首个内容源") { log.received(by: 0) == [true, false] }
        await controller.stopCasting()

        let row = try unwrap(await controller.snapshot.receivers.rows.first)
        let again = world.clock.scheduledCount
        await controller.cast(to: row)
        await world.passTheInviteCooldown(since: again)
        try await waitUntil("第二次投屏出画面") { isStreaming(await controller.snapshot) }
        try await report(night: true, from: car)
        try await waitUntil("车机报的夜间到达内容源") { log.received(by: 1) == [false, true] }
        try await world.emitFrame(0)
        try await waitUntil("第一帧到了车机") { await car.recorder.videoCount() >= 1 }

        let resized = world.clock.scheduledCount
        await car.reconfigure(width: 2348, height: 816)
        await world.passTheInviteCooldown(since: resized)
        try await waitUntil("换布局重来建出第三个源") { recorder.all.count == 3 }
        XCTAssertEqual(recorder.all, [true, false, true])
        await controller.stopCasting()
    }
}
