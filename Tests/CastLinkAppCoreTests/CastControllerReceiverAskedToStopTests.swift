import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

/// 用例自己拨的墙上的钟。
private final class WallClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_800_000_000)

    var now: Date { lock.withLock { current } }
    func advance(minutes: Double) { lock.withLock { current += minutes * 60 } }
}

private let onTheCarsWiFi = LocalAddress(interfaceName: "en0", address: "192.168.43.12", prefixLength: 24)
private let cellular = LocalAddress(interfaceName: "pdp_ip0", address: "10.20.30.40", prefixLength: 32)

/// 车机自己要求停止投屏（司机在车机上退出了投屏、车机换了别的连接；亿连车机发来「请手机停止服务」
/// `0x106F0`）：控制器这一层怎么收场：
///
/// - 这一次投屏正常结束——不是失败，没有失败卡，快照里说得出是车机那边停的；
/// - 算**人工断开**：之后十分钟之内不自动连回去——它多半还在列表里、还接邀请，一连就把它刚退出的投屏又拉
///   回来。下线又出现也不连；
/// - 放开的条件：用户自己再点开始；满了十分钟（重新开始找、它重新出现的那一下看），**只看时间**——手机的
///   网络动没动过不看；App 从后台回到前台、重新打开（这十分钟只管一直留在前台的那一段）。
///
/// 整条链路是真的：内容源（合成采集）→ 编排器 → 亿连宿 → 虚拟车机。虚拟车机模拟我们见过的一版车机收到停止后的行为：
/// 问完自己不关连接（靠手机拆）、广播照旧、邀请照旧接——所以「没有连回去」看的是它答应过几次邀请。
final class CastControllerReceiverAskedToStopTests: XCTestCase {
    private struct Rig: Sendable {
        let world = World()
        let car: VirtualEasyConnCar
        let addresses = VirtualLocalAddresses([onTheCarsWiFi, cellular])
        let wall = WallClock()
        let environment: CastEnvironment
        let controller: CastController

        init() {
            car = world.startCar(pullCount: 1_000_000)
            var environment = CastEnvironment(
                runtime: world.runtime, sinks: [world.sink, SelfSizedSink()], sources: world.sources,
                store: world.store, localAddresses: addresses)
            let wall = self.wall
            environment.wallClock = { wall.now }
            self.environment = environment
            controller = CastController(environment)
        }

        /// App 被系统收掉再打开：同一份存储、同一只墙上的钟，控制器是新的。
        func relaunched() -> CastController { CastController(environment) }

        var starts: [String?] { world.notes.notes(about: "cast.start").map { $0["by"] } }
        /// 没自动连的每一笔：为什么、是哪一种人工断开之后。
        var skipped: [String] {
            world.notes.notes(about: "cast.auto.skipped").map { "\($0["why"] ?? "") \($0["after"] ?? "")" }
        }
        /// 到点放开的每一笔：凭什么、是什么之后、过了多少毫秒。
        var released: [String] {
            world.notes.notes(about: "cast.auto.released").map {
                "\($0["by"] ?? "") \($0["after"] ?? "") \($0["afterMs"] ?? "")"
            }
        }

        /// 用户自己投成一次（车机上有画面）：这一台是「上次用的」了。`cast` 是这个世界里的第几次投屏。
        func castUntilStreaming(cast: Int = 1) async throws {
            let controller = self.controller
            try await waitUntil("车机出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
            await controller.cast(to: try unwrap(await controller.snapshot.receivers.rows.first))
            try await pictureArrives(cast: cast)
        }

        /// 第 `cast` 次投屏的内容源起来了，送一帧，等它到车机。
        func pictureArrives(cast: Int) async throws {
            let (controller, world, car) = (self.controller, self.world, self.car)
            let shown = await car.recorder.videoCount()
            try await waitUntil("第 \(cast) 次投屏的内容源起来了") {
                world.captures.count == cast && world.captures.latestSource?.isStarted == true
            }
            try await world.emitFrame(cast - 1)
            try await waitUntil("开始出画面") { isStreaming(await controller.snapshot) }
            try await waitUntil("画面到了车机") { await car.recorder.videoCount() > shown }
        }

        /// 车机请手机停止投屏；等控制器把这一次收掉、手机这头把连接拆了（车机读到了头）。
        func carAsksToStop() async throws {
            let (controller, car) = (self.controller, self.car)
            let answer = try await withTimeout("车机等到手机的应答", seconds: 10) { await car.requestStop() }
            XCTAssertEqual(answer, 0x106F1)
            try await waitUntil("这一次投屏收掉了") {
                let snapshot = await controller.snapshot
                return snapshot.session == nil && snapshot.lastEnding != nil
            }
            try await waitUntil("手机这头把连接拆了，车机读到了头") { await car.mirror.c2pEnded }
        }

        /// 车机下线又出现（它退出投屏、换连接的那一下可能就把广播收了再发）。回来的那份快照里，要自动连的话
        /// 已经在连了。给了 `away`：它不在的这一段有这么久。
        func carGoesOfflineAndComesBack(after away: TimeSpan? = nil) async throws {
            let (controller, world) = (self.controller, self.world)
            world.directory.withdraw(carServiceID)
            try await waitUntil("车机从列表里没了") { await controller.snapshot.receivers.rows.isEmpty }
            if let away { world.clock.advance(by: away) }
            world.announceCar()
            try await waitUntil("车机重新出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
        }
    }

    /// 收场：不是失败、说得出是车机停的、没有去重连。之后车机一直在列表里、下线又出现：都不自动连回去。
    /// 用户自己再点开始：照常投上。
    func testTheCastEndsWithoutAFailureAndTheCarIsNotConnectedBackUntilTheUserStartsAgain() async throws {
        let rig = Rig()
        await rig.controller.startDiscovery()
        rig.world.announceCar()
        try await rig.castUntilStreaming()
        try await rig.carAsksToStop()

        var snapshot = await rig.controller.snapshot
        XCTAssertEqual(snapshot.lastEnding?.cause, .receiverAskedToStop)
        XCTAssertNil(snapshot.lastFailure, "不是失败：没有失败卡")
        XCTAssertEqual(snapshot.receivers.rows.count, 1, "车机还在列表里")
        let notes = rig.world.notes
        XCTAssertEqual(notes.notes(about: "easyconn.stop.requested").count, 1)
        XCTAssertEqual(notes.notes(about: "session.stopped").map { $0["by"] }, ["receiver"])
        XCTAssertEqual(notes.notes(about: "cast.end").map { $0["cause"] }, ["receiverAskedToStop"])
        XCTAssertEqual(notes.notes(about: "cast.auto.held").count, 0, "不是「这一台不自动连」里存下来的那两种")
        XCTAssertEqual(notes.notes(about: "session.interrupted").count, 0, "没有当成掉线去重连")

        // 下线又出现：人工断开的十分钟里，不连。记了为什么没连、是哪一种断开。
        try await rig.carGoesOfflineAndComesBack()
        snapshot = await rig.controller.snapshot
        XCTAssertNil(snapshot.session, "不自动连回去")
        XCTAssertEqual(rig.starts, ["user"])
        XCTAssertEqual(Set(rig.skipped), ["stopped receiverAskedToStop"])
        let invites = await rig.car.mirror.invitesAnswered
        XCTAssertEqual(invites, 1, "车机只答应过头一次邀请")
        XCTAssertEqual(snapshot.lastEnding?.cause, .receiverAskedToStop, "那一句还在")

        // 用户自己点开始：投上，那一句清掉。亿连宿对同一台车机留的冷却先拨过去。
        rig.world.clock.advance(by: .seconds(1))
        try await rig.castUntilStreaming(cast: 2)
        XCTAssertEqual(rig.starts, ["user", "user"])
        snapshot = await rig.controller.snapshot
        XCTAssertNil(snapshot.lastEnding)

        // 用户点的那一下把它放开了：这之后它和平常一样——用户点停止、满了十分钟它再出现，照常自动连。
        await rig.controller.stopCasting()
        try await rig.carGoesOfflineAndComesBack(after: CastController.idleLongEnoughToRearm)
        try await waitUntil("放开之后：下一次上车照常自动连") { rig.starts == ["user", "user", "auto"] }
        try await rig.pictureArrives(cast: 3)
        await rig.controller.stopCasting()
    }

    /// 只看时间：按着的十分钟里手机的网络怎么动都不放开——Wi‑Fi 的地址换了一个、没了（人下了车）、又拿回
    /// 原来那个、个人热点的网卡起来又没了，车机每一回下线又出现都不连。原先「地址和那一刻不一样了」就放开：
    /// 网闪一下，刚在车机上退出的投屏又被拉回来。
    func testChangesOfNetworkWithinTheTenMinutesDoNotLetTheCarBeConnectedBack() async throws {
        let rig = Rig()
        await rig.controller.startDiscovery()
        rig.world.announceCar()
        try await rig.castUntilStreaming()
        try await rig.carAsksToStop()
        let hotspot = LocalAddress(interfaceName: "bridge100", address: "172.20.10.1", prefixLength: 28)
        let moved = LocalAddress(interfaceName: "en0", address: "192.168.43.57", prefixLength: 24)

        let networks: [[LocalAddress]] = [
            [moved, cellular], [cellular], [onTheCarsWiFi, cellular, hotspot], [onTheCarsWiFi, cellular],
        ]
        for addresses in networks {
            rig.addresses.set(addresses)
            await rig.controller.refreshLocalAddresses()
            try await rig.carGoesOfflineAndComesBack()
            let snapshot = await rig.controller.snapshot
            XCTAssertNil(snapshot.session, "网络动了（\(addresses.map(\.address))）：不算数，照旧不连")
        }
        XCTAssertEqual(rig.starts, ["user"])
        XCTAssertEqual(rig.released, [])
        let invites = await rig.car.mirror.invitesAnswered
        XCTAssertEqual(invites, 1)
    }

    /// 这十分钟只管一直留在前台的那一段：在车机上退出才 2 分钟，把 App 切出去再点回来，车机在——自动连回去
    /// （点开 App 就是要连）。没进过后台、只是又报了一声「到前台」的不算。
    func testComingBackFromTheBackgroundConnectsAgainEvenTwoMinutesAfterTheCarAskedToStop() async throws {
        let rig = Rig()
        await rig.controller.startDiscovery()
        rig.world.announceCar()
        try await rig.castUntilStreaming()
        try await rig.carAsksToStop()

        rig.wall.advance(minutes: 2)
        await rig.controller.applicationWillEnterForeground()
        try await rig.carGoesOfflineAndComesBack()
        let front = await rig.controller.snapshot
        XCTAssertNil(front.session, "一直在前台：车机上退出才 2 分钟，不自动连回去")
        XCTAssertEqual(rig.starts, ["user"])

        await rig.controller.applicationDidEnterBackground()
        rig.world.clock.advance(by: .seconds(1))
        await rig.controller.applicationWillEnterForeground()
        try await waitUntil("切出去再回来：自动连上了") { rig.starts == ["user", "auto"] }
        XCTAssertEqual(rig.released, ["foreground  "])
        try await rig.pictureArrives(cast: 2)
        let snapshot = await rig.controller.snapshot
        XCTAssertNil(snapshot.lastEnding)
        await rig.controller.stopCasting()
    }

    /// App 一直开在前台的人等不到「重新开始找」的那一下：满了十分钟，车机下线又出现的那一下放开、连上。差
    /// 一秒不到十分钟的那一下不连。
    func testOnceTheTenMinutesAreUpTheCarComingBackIsConnected() async throws {
        let rig = Rig()
        await rig.controller.startDiscovery()
        rig.world.announceCar()
        try await rig.castUntilStreaming()
        try await rig.carAsksToStop()

        try await rig.carGoesOfflineAndComesBack(after: .seconds(599))
        let early = await rig.controller.snapshot
        XCTAssertNil(early.session, "差 1 秒满十分钟：不连")
        XCTAssertEqual(rig.starts, ["user"])

        try await rig.carGoesOfflineAndComesBack(after: .seconds(1))
        try await waitUntil("满了十分钟它再出现：自动连上了") { rig.starts == ["user", "auto"] }
        XCTAssertEqual(rig.released, ["time receiverAskedToStop 600000"])
        try await rig.pictureArrives(cast: 2)
        await rig.controller.stopCasting()
    }

    /// 不跨重开：在车机上退出之后 App 被系统收掉、2 分钟后再打开，车机在——自动连（重新打开 App 就是要连）。
    func testTheHoldIsNotCarriedAcrossARelaunch() async throws {
        let rig = Rig()
        await rig.controller.startDiscovery()
        rig.world.announceCar()
        try await rig.castUntilStreaming()
        try await rig.carAsksToStop()
        await rig.controller.stopDiscovery()

        rig.wall.advance(minutes: 2)
        let second = rig.relaunched()
        await second.startDiscovery()
        try await waitUntil("重开之后自动连上了") { rig.starts == ["user", "auto"] }
        await second.stopCasting()
    }
}
