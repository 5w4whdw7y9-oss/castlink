import CarPlayLoopback
import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import EasyConnSink
import Foundation
import Simulation
import XCTest

/// 车载界面的昼夜到底是哪一条到了手机上：从 App 的控制器走到底——`CastController`
/// （`phoneAppearanceChanged(isDark:)`、车机报的昼夜）→ 编排器 → CarPlay 接收端（`CarPlayLoopbackSource`）→
/// 事件通道 → 脚本手机。`CastControllerDayNightTests` 用测试源验的是「内容源被调到了什么」；这里看的是手机在
/// 事件通道上**真收到**的 `setNightMode`，一条一条、按先后。
///
/// 昼夜模式优先级规则：本次投屏内车机未上报过时跟随手机深浅色；车机一旦上报则以车机为准，
/// 手机的不再转。断线重连、车机换布局控制器自己重来都算同一遍；用户停了再投是新的一遍。
///
/// 手机是脚本手机、车机是虚拟车机；真手机收到之后界面跟不跟着变没有验过。
final class CarPlayDayNightThroughControllerTests: XCTestCase {
    private static let sourceID = SourceID("carplay.loopback")

    /// 每个内容源**收下了**的昼夜，按源分开、按先后记（控制器每次重新开始都新建一个源）。另外数着内容源一共
    /// 收下了几下触控：车机屏上点的一下没到手机时，分得清是丢在进内容源之前还是之后（见 `Rig.tapReaches`）。
    private final class NightLog: @unchecked Sendable {
        private let lock = NSLock()
        private var bySource: [[Bool]] = []
        private var touchCount = 0

        func newSource() -> Int {
            lock.withLock {
                bySource.append([])
                return bySource.count - 1
            }
        }

        func add(_ night: Bool, to index: Int) { lock.withLock { bySource[index].append(night) } }

        func addTouch() { lock.withLock { touchCount += 1 } }

        /// 各个内容源到现在一共收下了几下触控（按下、移动、抬起各算一下）。
        var touches: Int { lock.withLock { touchCount } }

        /// 第 `index` 个内容源（从 0 数）收下的昼夜。
        func received(by index: Int) -> [Bool] {
            lock.withLock { index < bySource.count ? bySource[index] : [] }
        }
    }

    /// 包一层的内容源：里面是真的 CarPlay 接收端，什么都原样转给它；另外在里面那个**收下之后**记一笔昼夜。
    /// 用例拿它当「这一条已经进了接收端」的记号：控制器把手机的深浅色交给内容源是另一个任务在送，手机要是抢在
    /// 它送到之前接上来，开场说的还是旧值——等这个记号到了再让手机接上来，开场说什么就是确定的。
    private final class WatchedSource: ProjectionSource, @unchecked Sendable {
        private let inner: CarPlayLoopbackSource
        private let log: NightLog
        private let index: Int

        init(_ inner: CarPlayLoopbackSource, _ log: NightLog) {
            self.inner = inner
            self.log = log
            index = log.newSource()
        }

        var id: SourceID { inner.id }
        var capabilities: SourceCapabilities { inner.capabilities }

        func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
            try await inner.start(prefer: prefer, env: env)
        }

        func inject(_ event: InputEvent) async {
            await inner.inject(event)
            if case .nightMode(let night) = event { log.add(night, to: index) }
            if case .touch = event { log.addTouch() }
        }

        func reformat(to format: NegotiatedFormat) async -> Bool { await inner.reformat(to: format) }
        func stop() async { await inner.stop() }
        func endingBeforeFirstPicture() async -> ContentSourceEnding? {
            await inner.endingBeforeFirstPicture()
        }
    }

    private struct Rig {
        let clock = VirtualClock()
        let wire = InMemoryFabric()
        let notes = RecordingNotes()
        let nights = NightLog()
        let car: VirtualEasyConnCar
        let controller: CastController
        let phone: ScriptedCarPlayPhone

        init() {
            let car = VirtualEasyConnCar(
                width: 1908, height: 672, pullCount: 1_000_000, enforceFirstFrameCheck: true,
                reconnectable: true)
            let env = RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: wire, notes: notes)
            car.start(env: env)
            let identities = CarPlayIdentities()
            let nights = self.nights
            let source = SourceOption(id: CarPlayDayNightThroughControllerTests.sourceID) {
                WatchedSource(
                    CarPlayLoopbackSource(
                        accessoryID: identities.accessoryID, accessoryLTSK: identities.accessoryLTSK,
                        accessoryLTPK: identities.accessoryLTPK,
                        knownControllers: [identities.controllerID: identities.controllerLTPK]),
                    nights)
            }
            controller = CastController(
                CastEnvironment(
                    runtime: env, sinks: [EasyConnReverseSink(inviteCooldown: nil)], sources: [source],
                    store: InMemoryKeyValueStore(),
                    reconnect: ReconnectPolicy(maxReconnects: 4, backoff: .milliseconds(0))))
            self.car = car
            phone = ScriptedCarPlayPhone(fabric: wire, identities: identities, manners: .faithful)
        }

        /// 投到车机，等车机连上、这一次投屏的接收端听上（手机的车载界面还没接上来）。
        func cast(file: StaticString = #filePath, line: UInt = #line) async throws {
            try await controller.cast(toHost: "car", port: 10930, via: SinkID("easyconn.reverse"))
            try await waitUntilWaitingForThePhone(file: file, line: line)
        }

        func waitUntilWaitingForThePhone(file: StaticString = #filePath, line: UInt = #line) async throws {
            let (controller, notes, clock) = (self.controller, self.notes, self.clock)
            // 边等边让钟慢慢走：每看一眼 1 毫秒，一共最多 3 秒（为什么要走、为什么这么慢、为什么封在这儿，见
            // `VirtualClock.slowDrift()`）。
            let drift = clock.slowDrift()
            try await waitUntil("车机连上、接收端听上，等手机的车载界面", file: file, line: line) {
                drift.next()
                let snapshot = await controller.snapshot
                if snapshot.lastFailure != nil { return true }
                guard case .starting? = snapshot.session?.phase else { return false }
                return notes.notes(about: "carplay.receiver.listening").count
                    == notes.notes(about: "cast.start").count
            }
            let snapshot = await controller.snapshot
            guard case .starting? = snapshot.session?.phase else {
                throw WaitTimeout(description: "没投起来：\(String(describing: snapshot.lastFailure))")
            }
        }

        /// 手机的浅色（这一遍投屏的头一个值）进了头一个接收端。**手机接上来之前要先等它**：控制器把这个值交给
        /// 内容源是另一个任务在送，手机抢在它前面接上来的话，事件通道开场已经说过一遍「白天」，它到了再说
        /// 一遍——手机收到的是 `[白天, 白天, …]`，往下拿 `[白天, 夜里]` 逐条比的就永远等不到（长压里
        /// 等满 30 秒的那一条；快等、挤着跑每 1500 遍撞到 1 遍）。值一样，手机上没有后果，只是用例数不准。
        func thePhonesLightIsInTheReceiver(file: StaticString = #filePath, line: UInt = #line) async throws {
            let nights = self.nights
            try await waitUntil("手机的浅色进了接收端", file: file, line: line) {
                nights.received(by: 0) == [false]
            }
        }

        /// 手机的车载界面接上来、出两帧画面，等界面显示在投。
        func phoneCalls(file: StaticString = #filePath, line: UInt = #line) async throws
            -> ScriptedCarPlayPhone.Call
        {
            let call = try await phone.callAtTheAnnouncedSize()
            try await call.sendFrame()
            try await call.sendFrame()
            let controller = self.controller
            try await waitUntil("第一帧画面到手，界面显示在投", file: file, line: line) {
                if case .streaming? = await controller.snapshot.session?.phase { return true }
                return false
            }
            // 车机那一头也接好了再往下。假车机是先把画面口连给手机（接收端的 `connect` 当场返回、这一头就
            // 「在投」了）、之后才把自己的控制口登记成「这条会话的」；这当中去点车机的屏（`car.touch`），它
            // 手上还没有控制口，这一下发不出去（在那两步中间垫
            // 50 毫秒必现）。车机显示出一帧，它那一头的取帧循环已经在转，登记在那之前。
            let car = self.car
            try await waitUntil("车机显示出第一帧：它那一头的控制口接好了", file: file, line: line) {
                await car.recorder.videoCount() >= 1
            }
            return call
        }

        /// 车机报昼夜（业务口 `0x10200`，JSON `{night}`）。手机应答了才返回。
        func carReports(night: Bool) async throws {
            await car.sendC2P(0x10200, try JSONSerialization.data(withJSONObject: ["night": night]))
        }

        /// 司机在车机屏上点一下，等这一下到了手机的车载界面。事件通道上的命令是按先后到的：这一下到了，
        /// 排在它前面的昼夜就都已经到了——拿它当「前面的都送完了」的记号，不靠睡。假车机说这一下没发出去的
        /// 当场红（`VirtualEasyConnCar.touch` 的返回值）。
        func tapReaches(
            _ call: ScriptedCarPlayPhone.Call, _ what: String, file: StaticString = #filePath,
            line: UInt = #line
        ) async throws {
            let before = call.touchReports.count
            let intoTheSourceBefore = nights.touches
            let sentDown = await car.touch(.down, viewX: 400, viewY: 300)
            let sentUp = await car.touch(.up, viewX: 400, viewY: 300)
            XCTAssertTrue(
                sentDown && sentUp,
                "\(what)：车机屏上点的那一下没发出去（按下 \(sentDown)、抬起 \(sentUp)）：此刻没有会话、控制口没连着或者写不上",
                file: file, line: line)
            do {
                try await waitUntil("\(what)：车机上点的一下到了手机", file: file, line: line) {
                    call.touchReports.count >= before + 2
                }
            } catch {
                // 等不到的时候说出这一下走到了哪：车机发了、进了内容源几下、手机收到几份——丢在哪一半一眼看得出
                // （有一遍等满 30 秒、钟没动、前面的昼夜都对，当时没有这两个数，没法分）。
                XCTFail(
                    "\(what)：车机发了按下和抬起；进了内容源 \(nights.touches - intoTheSourceBefore) 下；"
                        + "手机收到 \(call.touchReports.count - before) 份触控报告",
                    file: file, line: line)
                throw error
            }
        }

        /// 边等「手机的深浅色稳住了、车载界面收到」时拨的钟：一拍 250 毫秒，拨够「稳住」那一段多一拍就不再拨
        /// （`VirtualClock.steps`）。拨够了条件还不成的，留给 `waitUntil` 自己超时——超时信息里钟的读数看得出
        /// 已经拨到头了。
        ///
        /// 为什么封顶、为什么这里还要多核一句：不封顶的话钟被拨到哪取决于看了几眼，也就是取决于机器忙不忙、
        /// 等待快不快。假手机只发了两帧，画面口从此没有动静，钟一旦被拨过亿连判活的门槛
        /// （`EasyConnLiveness.standard`），接收端就去重建画面口；假车机取帧那一圈退出时还会自己发一组默认回传，
        /// 里面有一条「夜里」。用例等的东西就全乱了：控制器多记一笔车机报的昼夜，之后车机屏上点的一下也到不了
        /// 手机（快等、挤着跑，现场里钟被拨到了 6–9.5 秒）。所以要这一段的那一刻就核：拨到头，钟的读数
        /// 也到不了最短的那个门槛——哪天门槛调短了、或者用例前面多拨了一段，红的是这一句，说得出为什么。
        func stepsUntilSettled(file: StaticString = #filePath, line: UInt = #line) -> BoundedSteps {
            let limit = TimeSpan(
                nanos: CastController.appearanceSettleTime.nanos + Rig.settleStride.nanos)
            XCTAssertLessThan(
                clock.now().nanos + limit.nanos, Rig.shortestLivenessThreshold.nanos,
                "这一段拨到头，钟会走过亿连判活最短的门槛：接收端要去重建画面口了", file: file, line: line)
            return clock.steps(of: Rig.settleStride, upTo: limit)
        }

        static let settleStride = TimeSpan.milliseconds(250)

        /// 亿连判活的几个门槛（连同绝对时限）里最短的那个。接收端用的是产品的默认值。
        static var shortestLivenessThreshold: TimeSpan {
            let liveness = EasyConnLiveness.standard
            let all = [
                liveness.videoStallAfter, liveness.controlStallAfter, liveness.c2pStallAfter,
                liveness.p2cStallAfter, liveness.silenceLimit,
            ]
            return TimeSpan(nanos: all.map(\.nanos).min() ?? 0)
        }

        /// 控制器记下的昼夜决定：`[第几次投屏, 谁报的, 0/1]`。
        var decisions: [[String?]] {
            notes.notes(about: "cast.daynight").map { [$0["n"], $0["from"], $0["night"]] }
        }

        func finish() async {
            await controller.stopCasting()
            await phone.shutdown()
        }
    }

    /// 界面报过手机是深色，车机什么都没报：手机的车载界面一接上，事件通道的开场说的就是「夜里」——不是先说
    /// 白天再改口。之后手机换成浅色，车载界面收到「白天」；值没变再报不重发。
    func testThePhonesOwnAppearanceIsWhatItsInCarInterfaceHearsFirstAndFollows() async throws {
        let rig = Rig()
        await rig.controller.phoneAppearanceChanged(isDark: true)
        try await rig.cast()
        let (controller, nights) = (rig.controller, rig.nights)
        // 初值是内容源起来之后才给的：等接收端收下了，手机再接上来。
        try await waitUntil("手机的深色进了接收端") { nights.received(by: 0) == [true] }
        let call = try await rig.phoneCalls()
        XCTAssertEqual(call.nightModes, [true], "开场就是夜里，没有先说白天")

        // 手机的深浅色变了，控制器可以等它稳住一会儿才算数（退到后台时系统会把外观来回拨两下），
        // 等多久按的是运行环境的钟：这里的钟不自己走，所以边等边拨——拨够「稳住」那一段多一拍就不再拨
        // （`Rig.stepsUntilSettled`）。
        await controller.phoneAppearanceChanged(isDark: false)
        let toLight = rig.stepsUntilSettled()
        try await waitUntil("手机换成浅色，车载界面收到白天") {
            toLight.next()
            return call.nightModes == [true, false]
        }
        await controller.phoneAppearanceChanged(isDark: false)
        await controller.phoneAppearanceChanged(isDark: true)
        let toDark = rig.stepsUntilSettled()
        try await waitUntil("再换回深色") {
            toDark.next()
            return call.nightModes == [true, false, true]
        }
        try await rig.tapReaches(call, "之后")
        XCTAssertEqual(call.nightModes, [true, false, true], "值没变的那一次没有重发")
        XCTAssertEqual(rig.decisions, [["1", "phone", "1"], ["1", "phone", "0"], ["1", "phone", "1"]])
        await rig.finish()
    }

    /// App 退到后台时，系统给多任务界面截图会把界面的深浅色来回拨两下，界面每变必报。控制器等一个变化稳住
    /// 一会儿（`CastController.appearanceSettleTime`）才算数，这期间变回去的当没发生过：手机的车载界面一条都
    /// 收不到，不会跟着闪一下。真变了、稳住了的那一次照常到。
    func testAnAppearanceThatFlipsBackBeforeItSettlesNeverReachesTheInCarInterface() async throws {
        let rig = Rig()
        await rig.controller.phoneAppearanceChanged(isDark: false)
        try await rig.cast()
        let (controller, nights, clock) = (rig.controller, rig.nights, rig.clock)
        try await waitUntil("手机的浅色进了接收端") { nights.received(by: 0) == [false] }
        let call = try await rig.phoneCalls()
        XCTAssertEqual(call.nightModes, [false])

        // 一反一正两下，中间钟只走了 100 毫秒。
        await controller.phoneAppearanceChanged(isDark: true)
        clock.advance(by: .milliseconds(100))
        await controller.phoneAppearanceChanged(isDark: false)
        // 钟再走过两倍的「稳住」时间（一小步一小步走，每步之后让控制器转一圈）：那一下「深」要是会算数，早该到了。
        let settle = CastController.appearanceSettleTime
        for _ in 0..<8 {
            clock.advance(by: TimeSpan(nanos: settle.nanos / 4))
            _ = await controller.snapshot
        }
        try await rig.tapReaches(call, "来回拨了两下、钟走过了之后")
        XCTAssertEqual(call.nightModes, [false], "稳住之前变回去的那两下，车载界面一条都没收到")
        XCTAssertEqual(nights.received(by: 0), [false])
        XCTAssertEqual(rig.decisions, [["1", "phone", "0"]])

        // 真变了、稳住了的那一次照常到。
        await controller.phoneAppearanceChanged(isDark: true)
        let steps = rig.stepsUntilSettled()
        try await waitUntil("稳住之后车载界面收到夜里") {
            steps.next()
            return call.nightModes == [false, true]
        }
        XCTAssertEqual(rig.decisions, [["1", "phone", "0"], ["1", "phone", "1"]])
        await rig.finish()
    }

    /// 谁都没报过：事件通道的开场照旧是白天（参考实现每次会话都说这一条），之后没有别的昼夜。
    func testWithNobodyReportingTheInCarInterfaceOpensInDaylight() async throws {
        let rig = Rig()
        try await rig.cast()
        let call = try await rig.phoneCalls()
        try await rig.tapReaches(call, "开场之后")
        XCTAssertEqual(call.nightModes, [false])
        XCTAssertEqual(rig.nights.received(by: 0), [], "没有人往接收端送过昼夜：开场那一条是接收端自己说的")
        XCTAssertEqual(rig.decisions, [])
        await rig.finish()
    }

    /// 车机报了昼夜之后听车机的：手机再怎么变，车载界面都收不到；车机自己再报的照到。
    func testOnceTheCarHasReportedThePhonesAppearanceNoLongerReachesTheInCarInterface() async throws {
        let rig = Rig()
        await rig.controller.phoneAppearanceChanged(isDark: false)
        try await rig.cast()
        let nights = rig.nights
        try await waitUntil("手机的浅色进了接收端") { nights.received(by: 0) == [false] }
        let call = try await rig.phoneCalls()
        XCTAssertEqual(call.nightModes, [false], "先是手机的浅色")

        try await rig.carReports(night: true)
        try await waitUntil("车机报了夜里，车载界面收到") { call.nightModes == [false, true] }
        // 手机变了两回（深、浅）：都不该到。接着车机报白天——它排在那两回后面，它到了、它后面的那一下点击也到了，
        // 前面要是有漏过去的早就到了。
        await rig.controller.phoneAppearanceChanged(isDark: true)
        await rig.controller.phoneAppearanceChanged(isDark: false)
        try await rig.tapReaches(call, "手机变了两回之后")
        XCTAssertEqual(call.nightModes, [false, true], "手机的两回都没有到车载界面")
        try await rig.carReports(night: false)
        try await waitUntil("车机又报了白天") { call.nightModes.count >= 3 }
        try await rig.tapReaches(call, "车机报了白天之后")
        XCTAssertEqual(call.nightModes, [false, true, false])
        XCTAssertEqual(nights.received(by: 0), [false, true, false], "进接收端的也只有这三条")
        XCTAssertEqual(
            rig.decisions, [["1", "phone", "0"], ["1", "receiver", "1"], ["1", "receiver", "0"]])
        await rig.finish()
    }

    /// 同一遍投屏里手机的车载界面挂断重拨：新的事件通道一开场说的就是最后定下来的昼夜（这里是车机报的夜里），
    /// 不用谁再报一遍。
    func testACallBackInTheSameCastOpensWithTheLatestDayNight() async throws {
        let rig = Rig()
        await rig.controller.phoneAppearanceChanged(isDark: false)
        try await rig.cast()
        try await rig.thePhonesLightIsInTheReceiver()
        let call = try await rig.phoneCalls()
        try await rig.carReports(night: true)
        try await waitUntil("车机报了夜里，车载界面收到") { call.nightModes == [false, true] }
        await call.hangUp()

        let again = try await rig.phone.callAtTheAnnouncedSize()
        try await again.sendFrame()
        try await rig.tapReaches(again, "重拨之后")
        XCTAssertEqual(again.nightModes, [true], "开场就是夜里")
        XCTAssertEqual(rig.decisions, [["1", "phone", "0"], ["1", "receiver", "1"]], "没有谁再报一遍")
        await rig.finish()
    }

    /// 车机换了一档布局、控制器自己重新开始（内容源是新的一个）：还是同一遍投屏，车机报过的夜里带给新的
    /// 内容源——手机的车载界面重新接上来，最后听到的是夜里；这期间手机的深浅色照旧不算数。
    func testARestartForANewLayoutCarriesWhatTheCarReportedToTheNewInCarInterface() async throws {
        let rig = Rig()
        await rig.controller.phoneAppearanceChanged(isDark: false)
        try await rig.cast()
        try await rig.thePhonesLightIsInTheReceiver()
        let call = try await rig.phoneCalls()
        try await rig.carReports(night: true)
        try await waitUntil("车机报了夜里，车载界面收到") { call.nightModes == [false, true] }

        rig.car.setRequestedSize(width: 1280, height: 720)
        let (clock, notes) = (rig.clock, rig.notes)
        let dropped = clock.scheduledCount
        await rig.car.dropSession()
        try await clock.firingZeroBackoffs(since: dropped, "控制器重新开始了一次") {
            notes.notes(about: "cast.start").count == 2
        }
        try await rig.waitUntilWaitingForThePhone()
        await call.hangUp()
        await rig.controller.phoneAppearanceChanged(isDark: true)
        await rig.controller.phoneAppearanceChanged(isDark: false)

        // 带过来的值是新的内容源起来之后才给的：等它进了新的接收端，手机再接上来——开场就该是夜里。
        let nights = rig.nights
        try await waitUntil("车机报过的夜里带给了新的接收端") { nights.received(by: 1) == [true] }
        let again = try await rig.phoneCalls()
        XCTAssertEqual([again.width, again.height], [1280, 720])
        try await rig.tapReaches(again, "重新开始之后")
        XCTAssertEqual(again.nightModes, [true], "开场就是夜里；手机这期间的深浅色没有盖过它")
        XCTAssertEqual(nights.received(by: 1), [true])
        XCTAssertEqual(
            rig.decisions, [["1", "phone", "0"], ["1", "receiver", "1"], ["2", "receiver", "1"]])
        await rig.finish()
    }

    /// 用户停了再投是新的一遍：上一遍里车机报过的夜里不带过来，从手机此刻的深浅色（浅）开始。
    func testANewCastStartsFromThePhonesAppearanceNotFromWhatTheCarSaidLastTime() async throws {
        let rig = Rig()
        await rig.controller.phoneAppearanceChanged(isDark: false)
        try await rig.cast()
        try await rig.thePhonesLightIsInTheReceiver()
        let call = try await rig.phoneCalls()
        try await rig.carReports(night: true)
        try await waitUntil("车机报了夜里，车载界面收到") { call.nightModes == [false, true] }
        await rig.controller.stopCasting()
        await call.hangUp()

        try await rig.cast()
        let nights = rig.nights
        try await waitUntil("第二遍从手机的浅色开始") { nights.received(by: 1) == [false] }
        let again = try await rig.phoneCalls()
        try await rig.tapReaches(again, "第二遍")
        XCTAssertEqual(again.nightModes, [false], "上一遍车机报的夜里没有带过来")
        XCTAssertEqual(nights.received(by: 1), [false])
        XCTAssertEqual(rig.decisions, [["1", "phone", "0"], ["1", "receiver", "1"], ["2", "phone", "0"]])
        await rig.finish()
    }
}
