import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CastLinkAppCore

/// 第二条宣告：另一台车机的，或者同一台车机换了地址之后、旧的那一条还没撤时并存的那一条。
private let secondServiceID = ServiceInstanceID(name: "EasyConn (2)", type: ServiceType("_EasyConn._tcp"))

/// 首页那张车机清单照人会碰到的先后走一遍：两台用过的车换着开、手机后连上网、车机换了地址。
///
/// 钟是虚拟的，墙上的钟由用例拨；宿是真的，对着仿真里的车机和服务目录。单样规矩各有各的用例
/// （`CarListInControllerTests`、`CarListBuilderTests`、`RememberedCarsTests`、
/// `CastControllerAutoConnectAfterStopTests`），这里看的是它们连起来之后清单上每一行的样子：哪一台算上次用的、
/// 哪一台自己连、什么时候说得了「未发现」、同一台车会不会变成两行。蓝牙那一路这里没接。
final class HomeCarListScenarioTests: XCTestCase {
    /// 界面订着的那条快照流上到过的每一份。流只留最新的一份：界面慢一拍时中间的几份它看不到，这里也一样——
    /// 所以拿它核的都是「到过的每一份里都不该有的事」，每一步该有的样子另在那一步当场问控制器。
    private final class Watcher: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [CastSnapshot] = []
        private var task: Task<Void, Never>?

        init(_ snapshots: AsyncStream<CastSnapshot>) {
            task = Task { [weak self] in
                for await snapshot in snapshots { self?.lock.withLock { self?.seen.append(snapshot) } }
            }
        }

        var all: [CastSnapshot] { lock.withLock { seen } }
        var latest: CastSnapshot? { lock.withLock { seen.last } }
        func cancel() { task?.cancel() }
    }

    private struct Car: Sendable {
        let name: String
        let identity: String
        let address: String
        let service: ServiceInstanceID
        /// 手机连着它的热点时拿到的地址。
        let phoneOnItsNetwork: LocalAddress
    }

    private static let wagon = Car(
        name: "宽屏车机", identity: "HU-0001", address: "192.168.43.77", service: carServiceID,
        phoneOnItsNetwork: LocalAddress(interfaceName: "en0", address: "192.168.43.20", prefixLength: 24))
    private static let camper = Car(
        name: "旅行车", identity: "HU-0002", address: "192.168.50.77", service: secondServiceID,
        phoneOnItsNetwork: LocalAddress(interfaceName: "en0", address: "192.168.50.20", prefixLength: 24))

    /// 一部手机：同一个仿真世界、同一份存储、同一只墙上的钟。控制器可以换新的（App 被收掉再打开）。
    private struct Scene: Sendable {
        let world: World
        let wall: TestWallClock
        let addresses: VirtualLocalAddresses
        let environment: CastEnvironment
        let controller: CastController
        let watcher: Watcher

        /// - Parameters:
        ///   - phoneAt: 手机此刻的局域网地址；空的是没连着哪个 Wi‑Fi。
        ///   - usedBefore: 之前投成过的那一台（记在用过的车机表里，带着投出画面的时刻）。它的「自动连接」默认
        ///     开着，露面就自己投；只看清单的用例先把开关关掉（`onlyLists`）。
        init(phoneAt: [LocalAddress], usedBefore: Car? = nil) {
            let world = World()
            if let car = usedBefore {
                RememberedCars(store: world.store).used(
                    DiscoveredPeer(
                        id: "\(car.address):10930", name: car.name, sinkID: world.sink.id,
                        identity: car.identity),
                    at: Date(timeIntervalSince1970: 1_799_000_000))
            }
            let wall = TestWallClock()
            let addresses = VirtualLocalAddresses(phoneAt)
            var environment = CastEnvironment(
                runtime: world.runtime, sinks: [world.sink], sources: world.sources, store: world.store,
                localAddresses: addresses)
            environment.carListProtocols = [world.sink.id]
            environment.wallClock = { wall.now }
            self.init(world: world, wall: wall, addresses: addresses, environment: environment)
        }

        private init(
            world: World, wall: TestWallClock, addresses: VirtualLocalAddresses, environment: CastEnvironment
        ) {
            self.world = world
            self.wall = wall
            self.addresses = addresses
            self.environment = environment
            controller = CastController(environment)
            watcher = Watcher(controller.snapshots)
        }

        /// App 被系统收掉再打开：原来那个控制器不找了、不再看它的流，换一个新的，存着的东西还在。
        func relaunched() async -> Scene {
            await controller.stopDiscovery()
            watcher.cancel()
            return Scene(world: world, wall: wall, addresses: addresses, environment: environment)
        }

        func id(of car: Car) -> String { "\(world.sink.id.raw)|\(car.identity)" }

        func now() async -> CastSnapshot { await controller.snapshot }

        /// 这台车此刻在清单里的那一项；清单里没有它为 nil。
        func entry(_ car: Car) async -> CarEntry? {
            let wanted = id(of: car)
            return await controller.snapshot.cars.first { $0.id == wanted }
        }

        /// 每一次开投是谁起的（`user` / `auto`），照先后。
        var starts: [String?] { world.notes.notes(about: "cast.start").map { $0["by"] } }

        /// 没自动连的每一笔：为什么、是哪一种人工断开之后。
        var skipped: [String] {
            world.notes.notes(about: "cast.auto.skipped").map { "\($0["why"] ?? "") \($0["after"] ?? "")" }
        }

        /// 「先不自动连」每一次是怎么放开的（`cast.auto.released` 的 `by`），照先后。
        var released: [String?] { world.notes.notes(about: "cast.auto.released").map { $0["by"] } }

        /// 车机上电（它的邀请口听着）。
        func powerOn(_ car: Car) { world.startCar(at: car.address) }

        /// 车机在网络上宣告自己。
        func announce(_ car: Car, at address: String? = nil, as service: ServiceInstanceID? = nil) {
            world.directory.publish(
                ServiceInstance(
                    id: service ?? car.service, addresses: [address ?? car.address], port: 49850,
                    txt: ["ec_name": car.name, "port": "10930", "huid": car.identity]))
        }

        func withdraw(_ car: Car) { world.directory.withdraw(car.service) }

        /// 把这台车机的「自动连接」关掉：它露面时只列出来，不自己投。
        func onlyLists(_ car: Car) async {
            await controller.setCarAutoConnect(false, for: id(of: car))
        }

        /// 手机的网卡换到这些地址上（空的是没连着哪个 Wi‑Fi），界面叫控制器重读一次。
        func phoneMoves(to addresses: [LocalAddress]) async {
            self.addresses.set(addresses)
            await controller.refreshLocalAddresses()
        }

        /// 没在投的时候时间过去这么久：两只钟一起走。（投着的时候只拨墙上的钟：程序的钟一下拨出去几十分钟，
        /// 会把会话里按它计的判活时限一起拨到点。）
        func idle(minutes: Double) {
            wall.advance(minutes: minutes)
            world.clock.advance(by: .seconds(Int64(minutes * 60)))
        }

        /// 点清单里这一台的「开始投屏」，等到出画面。
        func tapAndWaitForThePicture(_ car: Car, file: StaticString = #filePath, line: UInt = #line)
            async throws
        {
            let controller = self.controller
            await controller.cast(toCar: id(of: car))
            try await waitUntil("\(car.name)出画面了", file: file, line: line) {
                isStreaming(await controller.snapshot)
            }
        }

        /// 等界面那条流追上：最新到的一份和此刻问控制器要到的，清单和两路的说法都一样。
        func caughtUp(file: StaticString = #filePath, line: UInt = #line) async throws {
            let asked = await controller.snapshot
            let watcher = self.watcher
            try await waitUntil("界面那条流追上了", file: file, line: line) {
                watcher.latest?.cars == asked.cars && watcher.latest?.carSearch == asked.carSearch
            }
        }

        /// 收场：退到后台（不找了，时钟上不留闹钟），不再看那条流。
        func close() async {
            await controller.applicationDidEnterBackground()
            watcher.cancel()
        }
    }

    /// 这一项此刻说不说得了「未发现」（找过了、没找到）。蓝牙那一路这里没接，只看网络那一路。
    private static func saysNotFound(_ entry: CarEntry, _ snapshot: CastSnapshot) -> Bool {
        entry.isLookedForAndNotFound(snapshot.carSearch, viaBluetooth: false)
    }

    // MARK: 两台用过的车

    /// 家里两台车都用过。清单上两台一直都在。用过的、「自动连接」开着的车机，哪一台露面都自己连，不只是上次
    /// 用的那一台；投出画面之后「上次用的」换成它。点了停止之后一直留在前台：十分钟里它再出现不自己连，满了
    /// 十分钟再出现才连；切到别的 App 再回来，不等十分钟就照常自己连。「自动连接」关着的那一台露面只是列出来，
    /// 点了才投。
    func testTwoCarsUsedBeforeAreBothListedAndEitherConnectsByItselfUnlessItsSwitchIsOff() async throws {
        let (wagon, camper) = (Self.wagon, Self.camper)
        let firstDay = Scene(phoneAt: [wagon.phoneOnItsNetwork])
        let rows = [firstDay.id(of: wagon), firstDay.id(of: camper)]
        firstDay.powerOn(wagon)
        firstDay.powerOn(camper)

        // 头一天：先开的宽屏车机，后来换开旅行车——旅行车是上次用的那一台。
        await firstDay.controller.startDiscovery()
        firstDay.announce(wagon)
        try await waitUntil("宽屏车机在清单里") { await firstDay.entry(wagon)?.found == .network }
        let fresh = try unwrap(await firstDay.entry(wagon))
        XCTAssertFalse(fresh.remembered, "发现了、还没投成过：不是用过的")
        try await firstDay.tapAndWaitForThePicture(wagon)
        let usedTheWagonAt = firstDay.wall.now
        firstDay.wall.advance(minutes: 30)
        await firstDay.controller.stopCasting()
        firstDay.withdraw(wagon)
        try await waitUntil("宽屏车机从网络上撤了") { await firstDay.entry(wagon)?.found == [] }

        firstDay.idle(minutes: 5)
        await firstDay.phoneMoves(to: [camper.phoneOnItsNetwork])
        firstDay.announce(camper)
        try await waitUntil("旅行车在清单里") { await firstDay.entry(camper)?.found == .network }
        XCTAssertEqual(firstDay.starts, ["user"], "头一回见的车机不自己连")
        try await firstDay.tapAndWaitForThePicture(camper)
        let usedTheCamperAt = firstDay.wall.now
        var snapshot = await firstDay.now()
        XCTAssertEqual(snapshot.cars.map(\.id), rows, "两台各占一行")
        XCTAssertEqual(snapshot.cars.map(\.isLastUsed), [false, true], "上次用的换成旅行车")
        XCTAssertEqual(snapshot.cars.map(\.activity), [.none, .session(.presentNetwork)])
        firstDay.wall.advance(minutes: 30)
        await firstDay.controller.stopCasting()
        firstDay.withdraw(camper)
        try await waitUntil("旅行车从网络上撤了") { await firstDay.entry(camper)?.found == [] }

        // 第二天开的是宽屏车机。App 夜里被系统收掉过：重开之后头一份快照里两台就都在。
        firstDay.idle(minutes: 24 * 60)
        let nextDay = await firstDay.relaunched()
        await nextDay.phoneMoves(to: [wagon.phoneOnItsNetwork])
        snapshot = await nextDay.now()
        XCTAssertEqual(snapshot.cars.map(\.id), rows)
        XCTAssertEqual(snapshot.cars.map(\.name), ["宽屏车机", "旅行车"], "名字用记着的")
        XCTAssertEqual(snapshot.cars.map(\.remembered), [true, true])
        XCTAssertEqual(snapshot.cars.map(\.lastUsedAt), [usedTheWagonAt, usedTheCamperAt])
        XCTAssertEqual(snapshot.cars.map(\.isLastUsed), [false, true])
        XCTAssertEqual(snapshot.cars.map(\.found), [[], []])
        XCTAssertEqual(snapshot.cars.map(\.activity), [.none, .none], "上一次怎么收的场不跨重开")
        XCTAssertEqual(
            snapshot.cars.map(\.phoneIsOnItsNetwork), [true, false], "手机在宽屏车机的网段上，不在旅行车的")
        XCTAssertEqual(snapshot.cars.map { Self.saysNotFound($0, snapshot) }, [false, false], "还没找：不出结论")

        // 开始找，找满一个窗口两台都没出现：两台都说得了「未发现」。
        var mark = nextDay.world.clock.scheduledCount
        await nextDay.controller.startDiscovery()
        var counting = await nextDay.world.clock.newTimer(
            since: mark, lasting: CastController.networkSearchWindow)
        XCTAssertTrue(counting, "找满一个窗口的那只闹钟挂上了")
        nextDay.world.clock.advance(by: CastController.networkSearchWindow)
        try await waitUntil("找满了一个窗口") { await nextDay.now().carSearch.network.hasCompletedAWindow }
        snapshot = await nextDay.now()
        XCTAssertEqual(snapshot.cars.map { Self.saysNotFound($0, snapshot) }, [true, true])

        // 宽屏车机上电了：它不是上次用的那一台，可也是用过的、「自动连接」开着——不用点，自己连上。投出画面，
        // 「上次用的」换成它，时刻是这一次的。旅行车照旧没搜到。
        nextDay.idle(minutes: 1)
        nextDay.announce(wagon)
        try await waitUntil("宽屏车机露面：自己连上了") { nextDay.starts == ["user", "user", "auto"] }
        try await waitUntil("出画面了") { isStreaming(await nextDay.now()) }
        let usedTheWagonAgainAt = nextDay.wall.now
        snapshot = await nextDay.now()
        XCTAssertEqual(snapshot.cars.map(\.found), [.network, []])
        XCTAssertEqual(
            snapshot.cars.map(\.phoneIsOnItsNetwork), [nil, false], "搜到的那一台不再说在不在它的网段上")
        XCTAssertEqual(snapshot.cars.map(\.isLastUsed), [true, false])
        XCTAssertEqual(snapshot.cars.map(\.lastUsedAt), [usedTheWagonAgainAt, usedTheCamperAt])
        XCTAssertEqual(snapshot.cars.map(\.activity), [.session(.presentNetwork), .none])

        // 点了停止：这一行说得出上一次怎么收的；网络那一路从头数，另一台不在这一下改口「未发现」。
        mark = nextDay.world.clock.scheduledCount
        await nextDay.controller.stopCasting()
        snapshot = await nextDay.now()
        XCTAssertEqual(
            snapshot.cars.map(\.activity),
            [.ended(CarEnding(cause: .cast(.stoppedInApp), route: .presentNetwork)), .none])
        XCTAssertEqual(
            snapshot.cars.map { Self.saysNotFound($0, snapshot) }, [false, false], "收了场：从头数满才说")
        counting = await nextDay.world.clock.newTimer(
            since: mark, lasting: CastController.networkSearchWindow)
        XCTAssertTrue(counting, "收场之后重新数一个窗口")

        // 两分钟后它在网络上闪了一下（下线又出现）：点过停止，十分钟之内不自己连。
        nextDay.idle(minutes: 2)
        nextDay.withdraw(wagon)
        try await waitUntil("宽屏车机下线了") { await nextDay.entry(wagon)?.found == [] }
        nextDay.announce(wagon)
        try await waitUntil("宽屏车机又出现了") { await nextDay.entry(wagon)?.found == .network }
        snapshot = await nextDay.now()
        XCTAssertEqual(nextDay.starts, ["user", "user", "auto"], "点了停止才 2 分钟：不自己连")
        XCTAssertEqual(nextDay.skipped.last, "stopped stop", "记了为什么没连")
        XCTAssertNil(snapshot.session)

        // 又过了九分钟，它再下线、再出现：满了十分钟，上次用的这一台自己连上；旅行车那一行不动。
        nextDay.idle(minutes: 9)
        nextDay.withdraw(wagon)
        try await waitUntil("宽屏车机下线了") { await nextDay.entry(wagon)?.found == [] }
        nextDay.announce(wagon)
        try await waitUntil("满了十分钟再出现：自己连上了") {
            nextDay.starts == ["user", "user", "auto", "auto"]
        }
        try await waitUntil("出画面了") { isStreaming(await nextDay.now()) }
        snapshot = await nextDay.now()
        XCTAssertEqual(snapshot.cars.map(\.id), rows)
        XCTAssertEqual(snapshot.cars.map(\.activity), [.session(.presentNetwork), .none])
        XCTAssertEqual(snapshot.cars.map(\.isLastUsed), [true, false])
        await nextDay.controller.stopCasting()

        // 刚点了停止。切到别的 App 一分钟再回来：点开 App 就照常自动连，不等十分钟——它还在网络上，自己连上。
        await nextDay.controller.applicationDidEnterBackground()
        nextDay.idle(minutes: 1)
        await nextDay.controller.applicationWillEnterForeground()
        try await waitUntil("回到前台：自己连上了") {
            nextDay.starts == ["user", "user", "auto", "auto", "auto"]
        }
        try await waitUntil("出画面了") { isStreaming(await nextDay.now()) }
        XCTAssertEqual(nextDay.released.last, "foreground", "回到前台的那一下把「先不自动连」放开了")
        await nextDay.controller.stopCasting()

        // 旅行车的「自动连接」关掉了。过了一天开的是它：露面只列出来、记一笔为什么，点了才投。
        nextDay.withdraw(wagon)
        try await waitUntil("宽屏车机下线了") { await nextDay.entry(wagon)?.found == [] }
        await nextDay.onlyLists(camper)
        nextDay.idle(minutes: 24 * 60)
        await nextDay.phoneMoves(to: [camper.phoneOnItsNetwork])
        nextDay.announce(camper)
        try await waitUntil("旅行车搜到了") { await nextDay.entry(camper)?.found == .network }
        snapshot = await nextDay.now()
        XCTAssertEqual(nextDay.starts, ["user", "user", "auto", "auto", "auto"], "「自动连接」关着：不自己连")
        XCTAssertEqual(nextDay.skipped.last, "disabled ", "记了为什么没连")
        XCTAssertNil(snapshot.session)
        XCTAssertEqual(snapshot.cars.map(\.found), [[], .network])
        try await nextDay.tapAndWaitForThePicture(camper)
        snapshot = await nextDay.now()
        XCTAssertEqual(nextDay.starts, ["user", "user", "auto", "auto", "auto", "user"])
        XCTAssertEqual(snapshot.cars.map(\.isLastUsed), [false, true], "点了、投出画面：上次用的换成旅行车")
        XCTAssertEqual(snapshot.cars.map(\.id), rows, "从头到尾还是这两行")
        await nextDay.controller.stopCasting()
        await nextDay.close()
    }

    // MARK: 手机后连上网

    /// 打开 App 时手机没连着 Wi‑Fi，过了一阵才连上车机的热点，车机的宣告又晚了几秒才到：这当中到过界面的
    /// 每一份快照里，用过的那一台都没说过「未发现」。它后来真走了、又找满了一个窗口，才说。
    func testJoiningTheCarsNetworkLateNeverSaysNotFoundBeforeLookingThere() async throws {
        let wagon = Self.wagon
        let phone = Scene(phoneAt: [], usedBefore: wagon)
        let carID = phone.id(of: wagon)
        // 这一条看的是清单上那一句：它的「自动连接」关着，露面只列出来。
        await phone.onlyLists(wagon)
        var snapshot = await phone.now()
        XCTAssertEqual(snapshot.cars.map(\.id), [carID])

        var mark = phone.world.clock.scheduledCount
        await phone.controller.startDiscovery()
        var counting = await phone.world.clock.newTimer(
            since: mark, lasting: CastController.networkSearchWindow)
        XCTAssertTrue(counting)
        phone.world.clock.advance(by: .seconds(45))
        try await waitUntil("没有网络的那一阵过去了") { phone.world.clock.pendingDelays.isEmpty }
        snapshot = await phone.now()
        XCTAssertEqual(snapshot.carSearch.network, CarSearch.Path(state: .unavailable(.noLocalNetwork)))
        XCTAssertEqual(
            snapshot.cars.map { Self.saysNotFound($0, snapshot) }, [false], "网络那一路没在找：不下结论")

        // 手机连上了车机的热点（只重读了本机地址，发现没有重来）：从这一下数 8 秒。
        mark = phone.world.clock.scheduledCount
        await phone.phoneMoves(to: [wagon.phoneOnItsNetwork])
        counting = await phone.world.clock.newTimer(since: mark, lasting: CastController.networkSearchWindow)
        XCTAssertTrue(counting, "从连上的那一下数 8 秒")
        snapshot = await phone.now()
        XCTAssertEqual(
            snapshot.carSearch.network, CarSearch.Path(state: .searching, hasCompletedAWindow: false))
        XCTAssertEqual(
            snapshot.cars.map { Self.saysNotFound($0, snapshot) }, [false],
            "刚连上，车机的宣告还没到：不先说「未发现」")

        // 3 秒后车机的宣告到了。
        phone.world.clock.advance(by: .seconds(3))
        phone.announce(wagon)
        try await waitUntil("网络上找到了") { await phone.entry(wagon)?.found == .network }
        try await phone.caughtUp()
        let everSaid = phone.watcher.all.filter { published in
            published.cars.contains { $0.id == carID && Self.saysNotFound($0, published) }
        }
        XCTAssertEqual(everSaid.count, 0, "到过界面的每一份里都没说过「未发现」")
        XCTAssertTrue(
            phone.watcher.all.contains { $0.cars.first?.found == .network }, "前提：那条流上真到过东西")
        XCTAssertEqual(phone.starts, [], "「自动连接」关着：不自己连")

        // 在这个网络上找满了；之后它走了：这回是找过了、没找到。
        phone.world.clock.advance(by: .seconds(5))
        try await waitUntil("在这个网络上找满了") { await phone.now().carSearch.network.hasCompletedAWindow }
        phone.withdraw(wagon)
        try await waitUntil("它走了") { await phone.entry(wagon)?.found == [] }
        snapshot = await phone.now()
        XCTAssertEqual(snapshot.cars.map(\.id), [carID], "没搜到也还是这一行")
        XCTAssertEqual(snapshot.cars.map { Self.saysNotFound($0, snapshot) }, [true])
        // 上面「一份都没说过」拿的那一句判断，这一回在同一条流上是数得到的。
        try await phone.caughtUp()
        let saidNow = phone.watcher.all.filter { published in
            published.cars.contains { $0.id == carID && Self.saysNotFound($0, published) }
        }
        XCTAssertGreaterThan(saidNow.count, 0, "它真走了之后，流上到过说「未发现」的那一份")
        await phone.close()
    }

    // MARK: 同一台车机两条宣告

    /// 车机换了个地址又宣告了一遍，旧的那一条还没撤：网络上是两条，清单里还是一行——还是用过的那一台，带着
    /// 上次用的时刻，点它投的是头一条。旧的那一条撤了：还是这一行，投的换成剩下的那一条。
    func testOneCarAnnouncedAtTwoAddressesIsOneRow() async throws {
        let wagon = Self.wagon
        let phone = Scene(phoneAt: [wagon.phoneOnItsNetwork], usedBefore: wagon)
        let carID = phone.id(of: wagon)
        // 这一条看的是清单里有几行：它的「自动连接」关着，露面只列出来。
        await phone.onlyLists(wagon)
        await phone.controller.startDiscovery()
        phone.announce(wagon)
        try await waitUntil("网络上找到了") { await phone.entry(wagon)?.found == .network }
        phone.announce(wagon, at: "192.168.43.78", as: secondServiceID)
        try await waitUntil("网络上是两条") { await phone.now().receivers.rows.count == 2 }
        var snapshot = await phone.now()
        XCTAssertEqual(snapshot.cars.map(\.id), [carID], "清单里还是一行")
        var car = try unwrap(snapshot.cars.first)
        XCTAssertTrue(car.remembered, "没被后一条盖成没用过的")
        XCTAssertNotNil(car.lastUsedAt)
        XCTAssertEqual(car.found, .network)
        XCTAssertEqual(car.receiver?.peer.id, "192.168.43.77:10930", "投的是头一条")

        phone.withdraw(wagon)
        try await waitUntil("旧的那一条撤了") { await phone.now().receivers.rows.count == 1 }
        snapshot = await phone.now()
        XCTAssertEqual(snapshot.cars.map(\.id), [carID])
        car = try unwrap(snapshot.cars.first)
        XCTAssertTrue(car.remembered)
        XCTAssertEqual(car.found, .network)
        XCTAssertEqual(car.receiver?.peer.id, "192.168.43.78:10930", "投的换成剩下的那一条")

        phone.world.directory.withdraw(secondServiceID)
        try await waitUntil("都撤了") { await phone.entry(wagon)?.found == [] }
        snapshot = await phone.now()
        XCTAssertEqual(snapshot.cars.map(\.id), [carID], "都撤了也还是这一行")
        await phone.close()
    }
}
