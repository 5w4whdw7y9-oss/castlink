import CastLinkCore
import CastLinkPorts
import Simulation
import XCTest

@testable import CastLinkAppCore

/// 首页那张车机清单在控制器里：用过的车机什么时候记、网络上发现的怎么并进来、网络那一路此刻说得了什么、
/// 整台忘掉时名下存的东西清没清。蓝牙那一路这时还没接（恒为「没接上」）。
final class CarListInControllerTests: XCTestCase {
    private final class Wall: @unchecked Sendable {
        private let lock = NSLock()
        private var date = Date(timeIntervalSince1970: 1_800_000_000)
        var now: Date { lock.withLock { date } }
        func advance(by seconds: TimeInterval) { lock.withLock { date.addTimeInterval(seconds) } }
    }

    private final class Secrets: @unchecked Sendable {
        private let lock = NSLock()
        private var item: Data?

        var storage: CarWiFiSecretStorage {
            CarWiFiSecretStorage(
                read: { [self] in lock.withLock { item } },
                write: { [self] data in lock.withLock { item = data } },
                delete: { [self] in lock.withLock { item = nil } })
        }
    }

    private static let onTheCarsNetwork = LocalAddress(
        interfaceName: "en0", address: "192.168.43.20", prefixLength: 24)
    private static let atHome = LocalAddress(interfaceName: "en0", address: "192.168.1.5", prefixLength: 24)

    private struct Rig {
        let world: World
        let wall = Wall()
        let addresses: VirtualLocalAddresses
        let vault: CarWiFiVault
        let controller: CastController

        init(store: InMemoryKeyValueStore = InMemoryKeyValueStore(), vault: CarWiFiVault? = nil) {
            world = World(store: store)
            addresses = VirtualLocalAddresses([CarListInControllerTests.onTheCarsNetwork])
            self.vault = vault ?? CarWiFiVault(storage: Secrets().storage)
            var environment = CastEnvironment(
                runtime: world.runtime, sinks: [world.sink], sources: world.sources, store: store,
                localAddresses: addresses)
            environment.carListProtocols = [world.sink.id]
            environment.carWiFi = self.vault
            environment.wallClock = { [wall] in wall.now }
            controller = CastController(environment)
        }

        var carID: String { "\(world.sink.id.raw)|HU-0001" }

        func car(_ snapshot: CastSnapshot) -> CarEntry? { snapshot.cars.first { $0.id == carID } }

        /// 找到车机、投它、等到出画面。
        func castUntilPicture(file: StaticString = #filePath, line: UInt = #line) async throws {
            world.startCar()
            await controller.startDiscovery()
            world.announceCar()
            try await waitUntil("车机出现在列表里", file: file, line: line) {
                await controller.snapshot.receivers.rows.count == 1
            }
            let row = try unwrap(await controller.snapshot.receivers.rows.first, file: file, line: line)
            await controller.cast(to: row)
            try await waitUntil("出画面了", file: file, line: line) { isStreaming(await controller.snapshot) }
        }
    }

    /// 界面订着的那条快照流上最近到的一份。
    private final class Published: @unchecked Sendable {
        private let lock = NSLock()
        private var last: CastSnapshot?
        private var task: Task<Void, Never>?

        init(_ snapshots: AsyncStream<CastSnapshot>) {
            task = Task { [weak self] in
                for await snapshot in snapshots { self?.lock.withLock { self?.last = snapshot } }
            }
        }

        var latest: CastSnapshot? { lock.withLock { last } }
        func cancel() { task?.cancel() }
    }

    private func said(_ notes: RecordingNotes, about topic: String) -> [String] {
        notes.notes(about: topic).map { note in
            note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
        }
    }

    /// 组合根没说给哪种协议拼清单：清单恒为空，网络那一路说「这种协议用不着」，蓝牙那一路没接上——都不算在搜；
    /// 不为它数「找满一个窗口」。这种协议的车机投出了画面也不记进「用过的车机」（记了看不见、还占着位置）。
    func testWithoutAProtocolToListCarsForTheListStaysEmptyAndNothingIsRemembered() async throws {
        let world = World()
        let old = DiscoveredPeer(
            id: "192.168.43.77:10930", name: "旧车", sinkID: world.sink.id, identity: "HU-OLD")
        XCTAssertTrue(ReceiverMemory(store: world.store).remember(old))
        let controller = CastController(
            CastEnvironment(
                runtime: world.runtime, sinks: [world.sink], sources: world.sources, store: world.store))
        let published = Published(controller.snapshots)
        defer { published.cancel() }
        try await waitUntil("头一份到了") { published.latest != nil }
        let asked = await controller.snapshot
        XCTAssertEqual(published.latest?.carSearch, asked.carSearch, "流上的头一份和问控制器要的是同一个说法")
        XCTAssertEqual(asked.carSearch.network, CarSearch.Path(state: .unavailable(.otherProtocol)))
        world.startCar()
        await controller.startDiscovery()
        XCTAssertEqual(world.clock.pendingDelays, [], "不挂「找满一个窗口」的那只闹钟")
        world.announceCar()
        try await waitUntil("车机出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
        var snapshot = await controller.snapshot
        XCTAssertEqual(snapshot.cars, [])
        XCTAssertEqual(snapshot.carSearch.network, CarSearch.Path(state: .unavailable(.otherProtocol)))
        XCTAssertEqual(snapshot.carSearch.bluetooth, CarSearch.Path(state: .unavailable(.notWired)))
        XCTAssertFalse(snapshot.carSearch.isSearching)

        let row = try unwrap(snapshot.receivers.rows.first)
        await controller.cast(to: row)
        try await waitUntil("出画面了") { isStreaming(await controller.snapshot) }
        snapshot = await controller.snapshot
        XCTAssertEqual(snapshot.cars, [])
        XCTAssertEqual(snapshot.lastReceiver?.identity, "HU-0001", "「上次用的」照旧记")
        XCTAssertEqual(RememberedCars(store: world.store).all(), [])
        await controller.stopCasting()
    }

    /// 一台车机从头一次发现到用过：发现了就在清单里（还没用过）；投出画面的那一下记成用过的，带着那一刻；
    /// 点了停止，那一次怎么收的场挂在它名下；它从网络上撤了还列着，说得出手机在不在它上次的网段上；
    /// 重开 App（换一个控制器、同一份存储）它从头一份快照起就在。
    func testACarGoesFromFoundToRememberedAndStaysListedAfterItLeavesTheNetwork() async throws {
        let store = InMemoryKeyValueStore()
        let rig = Rig(store: store)
        let before = await rig.controller.snapshot
        XCTAssertEqual(before.cars, [], "没用过、没发现：空的")

        rig.world.startCar()
        await rig.controller.startDiscovery()
        rig.world.announceCar()
        try await waitUntil("车机出现在清单里") { await rig.controller.snapshot.cars.count == 1 }
        let found = try unwrap(rig.car(await rig.controller.snapshot))
        XCTAssertEqual(found.found, .network)
        XCTAssertFalse(found.remembered, "发现了、还没投成过：不是用过的")
        XCTAssertNil(found.lastUsedAt)
        XCTAssertEqual(found.settingsKey, rig.carID)
        XCTAssertEqual(found.name, "宽屏车机")
        XCTAssertEqual(found.activity, .none)

        rig.wall.advance(by: 100)
        let row = try unwrap(await rig.controller.snapshot.receivers.rows.first)
        await rig.controller.cast(to: row)
        try await waitUntil("出画面了") { isStreaming(await rig.controller.snapshot) }
        let casting = try unwrap(rig.car(await rig.controller.snapshot))
        XCTAssertTrue(casting.remembered, "投出了画面：记成用过的")
        XCTAssertEqual(casting.lastUsedAt, rig.wall.now, "用的是注入的墙上钟")
        XCTAssertTrue(casting.isLastUsed)
        XCTAssertEqual(casting.activity, .session(.presentNetwork))
        XCTAssertEqual(casting.receiver?.peer.identity, "HU-0001")

        await rig.controller.stopCasting()
        let stopped = try unwrap(rig.car(await rig.controller.snapshot))
        XCTAssertEqual(
            stopped.activity, .ended(CarEnding(cause: .cast(.stoppedInApp), route: .presentNetwork)))

        rig.world.directory.withdraw(carServiceID)
        try await waitUntil("车机从网络上撤了") { await rig.controller.snapshot.receivers.rows.isEmpty }
        // 没搜到也列着。
        let gone = try unwrap(rig.car(await rig.controller.snapshot))
        XCTAssertEqual(gone.found, [])
        XCTAssertNil(gone.receiver)
        XCTAssertEqual(gone.name, "宽屏车机", "名字用记着的")
        XCTAssertEqual(gone.phoneIsOnItsNetwork, true, "手机还在它上次的网段上")
        rig.addresses.set([Self.atHome])
        await rig.controller.refreshLocalAddresses()
        let home = try unwrap(rig.car(await rig.controller.snapshot))
        XCTAssertEqual(home.phoneIsOnItsNetwork, false, "回了家")

        let reopened = Rig(store: store)
        // 重开之后头一份快照里就有。
        let first = try unwrap(reopened.car(await reopened.controller.snapshot))
        XCTAssertTrue(first.remembered)
        XCTAssertEqual(first.lastUsedAt, rig.wall.now)
        XCTAssertEqual(first.found, [])
        XCTAssertEqual(first.activity, .none, "上一次怎么收的场不跨重开")
    }

    /// 网络那一路此刻说得了什么：没开始找是「停着」；开始找了是「在搜」，找满一个窗口之前不算找过；重新开始
    /// 找又从头算；手机没有局域网地址是「用不了」；退到后台（没在投）是「停着」。用过的车机「未发现」只在
    /// 找满之后才说得了。
    func testTheNetworkPathSaysWhatItIsDoingAndNotFoundOnlyAfterAWholeWindow() async throws {
        let store = InMemoryKeyValueStore()
        RememberedCars(store: store).used(
            DiscoveredPeer(
                id: "192.168.43.77:10930", name: "宽屏车机", sinkID: World().sink.id, identity: "HU-0001"),
            at: Date(timeIntervalSince1970: 1_799_000_000))
        let rig = Rig(store: store)
        var snapshot = await rig.controller.snapshot
        XCTAssertEqual(snapshot.carSearch.network, CarSearch.Path(state: .paused(.notStarted)))
        let car = try unwrap(rig.car(snapshot))
        XCTAssertFalse(car.isLookedForAndNotFound(snapshot.carSearch, viaBluetooth: false), "还没找：不出结论")

        let mark = rig.world.clock.scheduledCount
        await rig.controller.startDiscovery()
        snapshot = await rig.controller.snapshot
        XCTAssertEqual(
            snapshot.carSearch.network, CarSearch.Path(state: .searching, hasCompletedAWindow: false))
        XCTAssertTrue(snapshot.carSearch.isSearching)
        XCTAssertFalse(car.isLookedForAndNotFound(snapshot.carSearch, viaBluetooth: false), "刚开始找：不出结论")
        let armed = await rig.world.clock.newTimer(since: mark, lasting: CastController.networkSearchWindow)
        XCTAssertTrue(armed, "找满一个窗口的那只闹钟挂上了")
        XCTAssertEqual(CastController.networkSearchWindow, .seconds(8))

        // 找了 5 秒重新开始找：从头算，上一轮的那只闹钟撤了，钟上只有新的一只。
        rig.world.clock.advance(by: .seconds(5))
        await rig.controller.startDiscovery()
        XCTAssertEqual(rig.world.clock.pendingDelays, [CastController.networkSearchWindow])
        rig.world.clock.advance(by: .seconds(7))
        snapshot = await rig.controller.snapshot
        XCTAssertFalse(snapshot.carSearch.network.hasCompletedAWindow, "这一轮才找了 7 秒")

        rig.world.clock.advance(by: .seconds(1))
        try await waitUntil("找满了一个窗口") { await rig.controller.snapshot.carSearch.network.hasCompletedAWindow }
        snapshot = await rig.controller.snapshot
        XCTAssertTrue(car.isLookedForAndNotFound(snapshot.carSearch, viaBluetooth: false), "找过了、没找到")
        XCTAssertFalse(
            car.isLookedForAndNotFound(snapshot.carSearch, viaBluetooth: true), "蓝牙那一路没接上：不替它下结论")

        rig.addresses.set([])
        await rig.controller.refreshLocalAddresses()
        snapshot = await rig.controller.snapshot
        XCTAssertEqual(snapshot.carSearch.network, CarSearch.Path(state: .unavailable(.noLocalNetwork)))

        // 退到后台（没在投）：停着，不是「在搜」；刚挂上的那只闹钟不留在钟上。回到前台从头找。
        rig.addresses.set([Self.onTheCarsNetwork])
        await rig.controller.refreshLocalAddresses()
        await rig.controller.startDiscovery()
        XCTAssertEqual(rig.world.clock.pendingDelays, [CastController.networkSearchWindow])
        await rig.controller.applicationDidEnterBackground()
        snapshot = await rig.controller.snapshot
        XCTAssertEqual(snapshot.carSearch.network, CarSearch.Path(state: .paused(.notInFront)))
        XCTAssertFalse(snapshot.carSearch.isSearching)
        XCTAssertEqual(rig.world.clock.pendingDelays, [], "停下找接收端：时钟上不留定时器")
        await rig.controller.applicationWillEnterForeground()
        snapshot = await rig.controller.snapshot
        XCTAssertEqual(
            snapshot.carSearch.network, CarSearch.Path(state: .searching, hasCompletedAWindow: false))
    }

    /// 开始找的时候手机还没连上网，过了一阵才连上（或者换到了另一个网络）：「找满一个窗口」从连上的那一下
    /// 重新数——车机的宣告还没到的那一两秒，用过的车机不先写一句「未发现」。
    func testTheWindowStartsOverWhenThePhoneGetsOnANetwork() async throws {
        let store = InMemoryKeyValueStore()
        RememberedCars(store: store).used(
            DiscoveredPeer(
                id: "192.168.43.77:10930", name: "宽屏车机", sinkID: World().sink.id, identity: "HU-0001"),
            at: Date(timeIntervalSince1970: 1_799_000_000))
        let rig = Rig(store: store)
        rig.addresses.set([])
        var mark = rig.world.clock.scheduledCount
        await rig.controller.startDiscovery()
        var armed = await rig.world.clock.newTimer(since: mark, lasting: CastController.networkSearchWindow)
        XCTAssertTrue(armed)
        rig.world.clock.advance(by: CastController.networkSearchWindow)
        try await waitUntil("没有网络的那 8 秒过去了") { rig.world.clock.pendingDelays.isEmpty }
        var snapshot = await rig.controller.snapshot
        XCTAssertEqual(snapshot.carSearch.network, CarSearch.Path(state: .unavailable(.noLocalNetwork)))

        // 这才连上车机的网（只重读了本机地址，发现没有重来）。
        mark = rig.world.clock.scheduledCount
        rig.addresses.set([Self.onTheCarsNetwork])
        await rig.controller.refreshLocalAddresses()
        snapshot = await rig.controller.snapshot
        XCTAssertEqual(
            snapshot.carSearch.network, CarSearch.Path(state: .searching, hasCompletedAWindow: false))
        let car = try unwrap(rig.car(snapshot))
        XCTAssertFalse(car.isLookedForAndNotFound(snapshot.carSearch, viaBluetooth: false), "刚连上：不出结论")
        armed = await rig.world.clock.newTimer(since: mark, lasting: CastController.networkSearchWindow)
        XCTAssertTrue(armed, "从连上的那一下重新数 8 秒")
        rig.world.clock.advance(by: CastController.networkSearchWindow)
        try await waitUntil("在这个网络上找满了") {
            await rig.controller.snapshot.carSearch.network.hasCompletedAWindow
        }

        // 换到另一个网络（回了家）：又从头数。地址没变、只是再读一遍的不重来。
        await rig.controller.refreshLocalAddresses()
        snapshot = await rig.controller.snapshot
        XCTAssertTrue(snapshot.carSearch.network.hasCompletedAWindow, "网络没变：不从头数")
        rig.addresses.set([LocalAddress(interfaceName: "en0", address: "192.168.43.21", prefixLength: 24)])
        await rig.controller.refreshLocalAddresses()
        snapshot = await rig.controller.snapshot
        XCTAssertTrue(snapshot.carSearch.network.hasCompletedAWindow, "同一个网段里换了个地址：不从头数")
        rig.addresses.set([Self.atHome])
        await rig.controller.refreshLocalAddresses()
        snapshot = await rig.controller.snapshot
        XCTAssertFalse(snapshot.carSearch.network.hasCompletedAWindow, "换了网络：从头数")

        // 数到一半（5 秒）又换回去：再从头数，数到一半的那只闹钟撤掉——不然它到点会把还没数满的这一回算成满了。
        rig.world.clock.advance(by: .seconds(5))
        rig.addresses.set([Self.onTheCarsNetwork])
        await rig.controller.refreshLocalAddresses()
        XCTAssertEqual(rig.world.clock.pendingDelays, [CastController.networkSearchWindow])
    }

    /// 给一台还没投成过的车机存了热点（界面里存的、蓝牙里拿到后记下的，都走 `carWiFiSaved`）：它当场就是一台
    /// 用过的车机——名下存了东西的车机在清单里看得见、清得掉，不等下一次开 App。名字用存的时候它在列表里报的
    /// 那个。不是哪一台车机的键（同一种协议共用的、扫描到的、清单不列的协议的）不记。
    func testACarThatGetsAHotspotSavedIsListedAtOnce() async throws {
        let rig = Rig()
        let sink = rig.world.sink.id.raw
        rig.world.startCar()
        await rig.controller.startDiscovery()
        rig.world.announceCar()
        try await waitUntil("车机出现在清单里") { await rig.controller.snapshot.cars.count == 1 }
        let found = try unwrap(rig.car(await rig.controller.snapshot))
        XCTAssertFalse(found.remembered)

        try rig.vault.save(networkName: "car-ap", password: "12345678", for: rig.carID)
        await rig.controller.carWiFiSaved(for: rig.carID, networkName: "car-ap")
        let saved = try unwrap(rig.car(await rig.controller.snapshot))
        XCTAssertTrue(saved.remembered, "存了热点：当场是一台用过的车机")
        XCTAssertNil(saved.lastUsedAt, "没投成过：没有时刻")

        rig.world.directory.withdraw(carServiceID)
        try await waitUntil("车机从网络上撤了") { await rig.controller.snapshot.receivers.rows.isEmpty }
        let gone = try unwrap(rig.car(await rig.controller.snapshot))
        XCTAssertEqual(gone.name, "宽屏车机")
        XCTAssertEqual(gone.phoneIsOnItsNetwork, true, "端点也记下了")

        for key in [
            "\(sink)|", "\(sink)|\(ReceiverInterfaceSize.scannedIdentity)", "another.protocol|HU-ELSE",
        ] {
            await rig.controller.carWiFiSaved(for: key, networkName: "car-ap")
        }
        let after = await rig.controller.snapshot
        XCTAssertEqual(after.cars.map(\.id), [rig.carID])
        XCTAssertEqual(RememberedCars(store: rig.world.store).all().map(\.key), [rig.carID])
    }

    /// 按车机开投（`cast(toCar:)`）网络上搜到着的那一台：直接投那一行，那一次挂在它那一项上。
    func testCastingACarFromTheListCastsTheRowFoundOnTheNetwork() async throws {
        let rig = Rig()
        rig.world.startCar()
        await rig.controller.startDiscovery()
        rig.world.announceCar()
        try await waitUntil("车机出现在清单里") { await rig.controller.snapshot.cars.count == 1 }
        await rig.controller.cast(toCar: rig.carID)
        try await waitUntil("出画面了") { isStreaming(await rig.controller.snapshot) }
        let casting = try unwrap(rig.car(await rig.controller.snapshot))
        XCTAssertEqual(casting.activity, .session(.presentNetwork))
        rig.world.clock.advance(by: .seconds(8))
        try await waitUntil("投着的时候网络那一路早找满了") {
            await rig.controller.snapshot.carSearch.network.hasCompletedAWindow
        }
        // 收场的那一下从头数：别的没搜到的车机不在这一下整片改口「未发现」，再找满一个窗口才说。
        await rig.controller.stopCasting()
        let stopped = await rig.controller.snapshot
        XCTAssertEqual(
            stopped.carSearch.network, CarSearch.Path(state: .searching, hasCompletedAWindow: false))
        rig.world.clock.advance(by: .seconds(8))
        try await waitUntil("又找满了一个窗口") {
            await rig.controller.snapshot.carSearch.network.hasCompletedAWindow
        }
    }

    /// 「删除此车机」之后它不再是用过的：还在网络上的照旧列着（搜到的、没用过的），撤了之后整行没了；重开也
    /// 不回来。
    func testADeletedCarIsNoLongerARememberedCar() async throws {
        let store = InMemoryKeyValueStore()
        let rig = Rig(store: store)
        try await rig.castUntilPicture()
        await rig.controller.stopCasting()
        let before = try unwrap(rig.car(await rig.controller.snapshot))
        XCTAssertTrue(before.remembered)

        let deleted = await rig.controller.deleteCar(receiverKey: rig.carID)
        XCTAssertTrue(deleted)
        let after = try unwrap(rig.car(await rig.controller.snapshot))
        XCTAssertFalse(after.remembered, "还在网络上：列着，可不是用过的了")
        XCTAssertEqual(after.found, .network)
        XCTAssertEqual(after.activity, .none, "上一次的收场跟着删了")
        XCTAssertEqual(RememberedCars(store: store).all(), [])

        rig.world.directory.withdraw(carServiceID)
        try await waitUntil("车机从网络上撤了") { await rig.controller.snapshot.receivers.rows.isEmpty }
        let gone = await rig.controller.snapshot
        XCTAssertEqual(gone.cars, [])
        let reopened = Rig(store: store)
        let first = await reopened.controller.snapshot
        XCTAssertEqual(first.cars, [])
    }
}
