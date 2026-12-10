import CastLinkCore
import CastLinkPorts
import EasyConnProtocol
import EasyConnSink
import Foundation
import Simulation
import XCTest

@testable import CastLinkAppCore

/// 车机连上热点之后在那张网上不宣告自己的那条路，拿真的那几样从头串到尾：真的蓝牙连接器 + 真的控制器 +
/// 真的亿连宿，对着仿真里的车机——蓝牙那一半走真的问答，网络那一半在内存网络上听着邀请口、走真的握手。
/// 内容源是替身；蓝牙的通道是替身，连哪一台照真通道的规矩挑（点了名的只连记号对得上的那一台）。
///
/// 这样的车机是对它多半在的地址试连找到的，找到时没有身份；它在握手里报了自己的编号，就照那台真车记。别处
/// 各有单样的用例（试连那一段、认身份那一下拿假接收端摆的），这里看连起来之后：头一趟投成了记下的是谁、
/// 下一回它照常宣告时自不自己连、再在蓝牙里听到它时认不认得出、自不自己投；两台都在跟前时点哪一台连的
/// 就是哪一台。
final class CarFoundByProbingThroughControllerTests: XCTestCase {
    private final class Box<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Value
        init(_ value: Value) { self.value = value }
        var now: Value { lock.withLock { value } }
        func change(_ work: (inout Value) -> Void) { lock.withLock { work(&value) } }
    }

    /// 一台车机：蓝牙里的那一半、它自己热点网络上的那一半，用的是成套的同一份身份。
    private struct Car: Sendable {
        let identity: VirtualCarIdentity
        let hotspotName: String
        let hotspotPassword: String
        /// 它在自己热点上的地址；邀请口在这个地址上听着。
        let gateway: String
        /// 手机连着它的热点时拿到的地址。
        let phoneOnItsNetwork: LocalAddress

        static let wagon = Car(
            identity: .wagon, hotspotName: "Car-AP", hotspotPassword: "car-pass-12", gateway: "192.168.43.1",
            phoneOnItsNetwork: phone(at: "192.168.43.230"))
        static let camper = Car(
            identity: .camper, hotspotName: "Camper-AP", hotspotPassword: "camper-pass-34",
            gateway: "192.168.50.1", phoneOnItsNetwork: phone(at: "192.168.50.230"))

        private static func phone(at address: String) -> LocalAddress {
            LocalAddress(interfaceName: "en0", address: address, prefixLength: 24)
        }

        /// 这台车机名下存东西用的键、它在清单里那一项的标识。
        var key: String {
            ReceiverInterfaceSize.key(sinkID: Chain.sinkID.raw, identity: identity.announcedHUID)
        }

        /// 还是这台车机，蓝牙里的两样记号变了（手机给这台设备换了标识、车机换了广播里的内容）。
        func withBluetoothMarks(device: String, advertisement: String) -> Car {
            var changed = identity
            changed.bluetoothDevice = device
            changed.bluetoothAdvertisement = advertisement
            return Car(
                identity: changed, hotspotName: hotspotName, hotspotPassword: hotspotPassword,
                gateway: gateway, phoneOnItsNetwork: phoneOnItsNetwork)
        }
    }

    /// 和假蓝牙车机之间的那条通道：手机写来一块，车机的回答当场推回来。`car` 为 nil 是这一回连不上谁（点了名的
    /// 那一台不在跟前，也没有退得到的）。`standsIn`：连的不是点名的那一台，是退到的那一台——真通道要等这一回
    /// 听的工夫到头才连它。
    private final class Link: BluetoothCarLink, @unchecked Sendable {
        let car: Car?
        let standsIn: Bool
        private let radio: VirtualEasyConnBluetoothCar?
        private let report = Box<(@Sendable (BluetoothCarLinkEvent) -> Void)?>(nil)

        init(_ car: Car?, _ radio: VirtualEasyConnBluetoothCar?, standsIn: Bool) {
            self.car = car
            self.radio = radio
            self.standsIn = standsIn
        }

        func reports(to report: @escaping @Sendable (BluetoothCarLinkEvent) -> Void) {
            self.report.change { $0 = report }
        }
        func send(_ event: BluetoothCarLinkEvent) { report.now?(event) }
        func write(_ chunk: Data, done: @escaping @Sendable (Bool) -> Void) {
            let pushed = radio?.written(chunk) ?? []
            done(true)
            pushed.forEach { send(.received($0)) }
        }
        func close() {}
        func keep() {}
    }

    /// 一部手机，对着一台或几台车机。
    private final class Chain: @unchecked Sendable {
        static let sinkID = SinkID("easyconn.reverse")
        static let service = ServiceInstanceID(name: "EasyConn", type: ServiceType("_EasyConn._tcp"))

        let cars: [Car]
        /// 此刻在跟前、蓝牙里连得上的那几台，照通道听到它们的先后。一开始是头一台。
        let nearby: Box<[Car]>
        let clock = VirtualClock()
        let directory = InMemoryServiceDirectory()
        let notes = RecordingNotes()
        let store = InMemoryKeyValueStore()
        let addresses = VirtualLocalAddresses([])
        let wall = Box(Date(timeIntervalSince1970: 1_800_000_000))
        let source = ScriptedSource()
        let monitor: LocalLinkMonitor
        let vault: CarWiFiVault
        let controller: CastController
        let connector: BluetoothCarConnector
        /// 蓝牙里此刻有谁在广播，和照规矩一段一段听它的那一圈（要用的那一条自己 `startListening()` 接上）。
        let air = VirtualBluetoothAir()
        let listening: VirtualBluetoothListening
        private let links = Box<[Link]>([])
        private var watching: [Task<Void, Never>] = []

        init(cars: [Car] = [.wagon]) {
            self.cars = cars
            nearby = Box(Array(cars.prefix(1)))
            let (clock, notes, addresses, wall, store) = (
                self.clock, self.notes, self.addresses, self.wall, self.store
            )
            let wire = InMemoryFabric(clock: clock)
            let monitor = LocalLinkMonitor(addresses: addresses, clock: clock, notes: notes)
            self.monitor = monitor
            // 每台车机网络那一半：邀请口在它自己热点的那个地址上听着，握手里报的编号是成套的那一份。它不在服务
            // 目录里登记——在这张网上不宣告自己。
            for (index, car) in cars.enumerated() {
                let invite = TransportEndpoint(host: car.gateway, port: 10930)
                let random = DeterministicRandom(seed: 2 + UInt64(index))
                VirtualEasyConnCar(
                    inviteEndpoint: invite, width: 1280, height: 720, pullCount: 1_000_000,
                    reconnectable: true, reportedHUID: car.identity.serial
                ).start(env: RuntimeEnv(clock: clock, random: random, fabric: wire))
            }
            let runtime = RuntimeEnv(
                clock: clock, random: DeterministicRandom(seed: 1), fabric: wire, connectivity: monitor,
                serviceBrowser: directory, localAddresses: addresses, notes: notes)
            let secret = Box<Data?>(nil)
            let vault = CarWiFiVault(
                storage: CarWiFiSecretStorage(
                    read: { secret.now }, write: { data in secret.change { $0 = data } },
                    delete: { secret.change { $0 = nil } }),
                notes: notes)
            self.vault = vault
            let source = self.source
            var environment = CastEnvironment(
                runtime: runtime, sinks: [EasyConnReverseSink(inviteCooldown: nil)],
                sources: [SourceOption(id: source.id) { source }], store: store, localAddresses: addresses)
            environment.wallClock = { wall.now }
            // 以下几句照 App 入口的接法。
            let late = Box<BluetoothCarConnector?>(nil)
            environment.carListProtocols = [Self.sinkID]
            environment.allowsBluetoothCast = true
            environment.carWiFi = vault
            environment.autoConnectBlocker = CarWiFiForCast.autoConnectBlocker(
                vault: vault, override: nil, castsOverWiFi: { _ in true }, probesOnCarNetwork: true)
            environment.hotspotFlow = CarWiFiForCast.hotspotFlow(
                vault: vault, override: nil, castsOverWiFi: { _ in true },
                aim: { late.now?.aim($0) },
                askCar: { await late.now?.connectEvenIfNotHeard() },
                stopAsking: { await late.now?.cancel() },
                askCarAndWait: { await late.now?.connectEvenIfNotHeardAndWait() ?? .calledOff },
                carIsHeard: { late.now?.hearsACar ?? false })
            environment.castBegan = { late.now?.castBegan() }
            environment.castEnded = { late.now?.castEnded() }
            environment.bluetoothCarLocated = { receiver in late.now?.carLocated(as: receiver) }
            let controller = CastController(environment)
            self.controller = controller

            // 每台车机蓝牙那一半：问它要热点，给的是它自己的那一组。
            var radios: [String: VirtualEasyConnBluetoothCar] = [:]
            for car in cars {
                var behavior = VirtualEasyConnBluetoothCar.Behavior()
                behavior.network?.ssid = car.hotspotName
                behavior.network?.password = car.hotspotPassword
                behavior.serial = car.identity.serial
                radios[car.identity.serial] = VirtualEasyConnBluetoothCar(behavior)
            }
            let (links, nearby, radioOf) = (self.links, self.nearby, radios)
            let connector = BluetoothCarConnector(
                makeScript: { answered in
                    EasyConnBluetoothProbeScript.make(
                        phoneType: 1, phoneID: "install-0001", requestsBuildNet: true, answered: answered)
                },
                // 通道照真的那一条的规矩挑连哪一台：没点名的，听到的头一台像车机的就连；脚本里点了名的只连记号对得
                // 上的那一台，它不在跟前时照 `BluetoothNamedCar` 退——恰好听到一台认不出的、又不是别的记着的车。
                openLink: { script, events in
                    let near = nearby.now
                    var (car, standsIn) = (near.first, false)
                    if let only = script.only {
                        var named = BluetoothNamedCar(
                            only: only, notThese: script.notThese, mayStandIn: script.mayStandIn)
                        car = near.first { car in
                            let heard = named.heard(
                                key: car.identity.bluetoothDevice, device: car.identity.bluetoothDevice,
                                advertisement: car.identity.bluetoothAdvertisement, looksLikeCar: true)
                            return heard == .theOne
                        }
                        if car == nil, let key = named.standIn {
                            car = near.first { $0.identity.bluetoothDevice == key }
                            standsIn = true
                        }
                    }
                    let link = Link(car, car.flatMap { radioOf[$0.identity.serial] }, standsIn: standsIn)
                    link.reports(to: events)
                    links.change { $0.append(link) }
                    return .init(link: link, start: {})
                },
                cast: { name, network in
                    await controller.castToCarHeardOverBluetooth(
                        named: name ?? "车机",
                        wifi: CarWiFiCredentials(networkName: network.name, password: network.password),
                        via: Chain.sinkID)
                },
                castOnPresentNetwork: { await controller.castToCarAlreadyOnTheNetwork(via: Chain.sinkID) },
                stopCast: { await controller.stopCasting() },
                notes: notes, clock: clock, marksStore: store)
            self.connector = connector
            late.change { $0 = connector }
            let listening = VirtualBluetoothListening(air: air, clock: clock, connector: connector)
            self.listening = listening
            // App 入口一直看着的两样，照它的接法：
            watching = [
                // 连接器每走一步照先后报给控制器（控制器自己起的那一回，它把那几步挂到清单里那一台名下），再说给
                // 听的那一圈它是不是正办着。
                Task {
                    for await state in connector.connections() {
                        await controller.bluetoothConnection(state)
                        listening.connectorIsWorking(state.isWorking)
                    }
                },
                // 每一份快照：没在投、清单里有车机，「蓝牙听到车机」那一组收起来；有没有一次投屏说给听的那一圈。
                Task {
                    for await snapshot in controller.snapshots {
                        if snapshot.session == nil, !snapshot.receivers.rows.isEmpty { connector.dismiss() }
                        listening.castingChanged(to: snapshot.session != nil)
                    }
                },
            ]
        }

        deinit { watching.forEach { $0.cancel() } }

        /// 听车机的那一圈接上：报来的那几声照先后交给控制器（它什么时候听、什么时候停，照上面那两样）。返回的
        /// 任务用完要取消。
        func startListening() -> [Task<Void, Never>] {
            let (listening, controller) = (self.listening, self.controller)
            return [Task { await listening.deliver { await controller.bluetoothListening($0) } }]
        }

        /// App 退到后台：听的那一圈、连接器、控制器各说一声（App 入口就是这样叫的）。
        func theAppGoesToTheBackground() async {
            listening.leftFront()
            connector.leftForeground()
            await controller.applicationDidEnterBackground()
        }

        /// App 回到前台。
        func theAppComesBackToTheFront() async {
            await controller.applicationWillEnterForeground()
            connector.cameToForeground()
            listening.cameToFront()
        }

        /// 头一台车机的那几样（只摆一台的用例直接用）。
        var identity: VirtualCarIdentity { cars[0].identity }
        var carKey: String { cars[0].key }

        /// 每一次开投是谁起的（`user` / `auto` / `heard`），照先后。
        var starts: [String?] { notes.notes(about: "cast.start").map { $0["by"] } }

        /// 蓝牙一键开投走到了哪几步（`ble.cast.stage` 的 `stage`），照先后。
        var stages: [String?] { notes.notes(about: "ble.cast.stage").map { $0["stage"] } }

        /// 连接器建过几条蓝牙通道。
        var linkCount: Int { links.now.count }

        /// 连接器每一回起头点没点名（`ble.connect state=started` 的 `named`：点了名的是 `1`，没点的没有这一项）。
        var namedStarts: [String?] {
            notes.notes(about: "ble.connect").filter { $0["state"] == "started" }.map { $0["named"] }
        }

        /// 连接器最近建的那条通道连的是哪一台（这一回连不上谁为 nil）。
        var newestLinkIsTo: VirtualCarIdentity? { links.now.last?.car?.identity }

        /// 连接器最近建的那条通道连的是不是退到的那一台（点了名的那一台没听到）。
        var newestLinkStandsIn: Bool { links.now.last?.standsIn ?? false }

        /// 连接器最近建的那条通道这一回连不上谁：听的工夫到头，照「没听到车机」收场。
        func theNewestLinkHearsNoCar() {
            links.now.last?.send(.closed(.noCar))
        }

        /// 蓝牙里听到车机（此刻在跟前的那一台）、用户点了那一组：连接器建了通道，往下见
        /// `theNewestLinkOpensAndTheCarGivesItsHotspot`。
        func tapTheCarHeardOverBluetooth(file: StaticString = #filePath, line: UInt = #line) async throws {
            connector.bluetoothIs(.usable)
            connector.heard(name: nearby.now.first?.identity.name)
            let mark = clock.scheduledCount
            await connector.connect()
            try await theNewestLinkOpensAndTheCarGivesItsHotspot(since: mark, file: file, line: line)
        }

        /// 连接器新建的那条通道连上（报它连的那一台的两样记号）、开了，脚本等的那一秒过去：车机给了热点，控制器
        /// 照「蓝牙听到的车机」开投、等手机连上它的热点。`mark` 是建这条通道之前钟上的记号。
        func theNewestLinkOpensAndTheCarGivesItsHotspot(
            since mark: Int, file: StaticString = #filePath, line: UInt = #line
        ) async throws {
            let link = try XCTUnwrap(links.now.last, "连接器建了通道", file: file, line: line)
            let car = try XCTUnwrap(link.car, "这条通道连得上一台车机", file: file, line: line)
            link.send(.connecting)
            link.send(.identified(car.identity.marks))
            link.send(.connected)
            link.send(.opened(maximumChunk: 20))
            let settling = await clock.newTimer(since: mark, lasting: EasyConnBluetooth.settleBeforeFirstStep)
            XCTAssertTrue(settling, "通道开了之后脚本先等一会儿", file: file, line: line)
            clock.advance(by: EasyConnBluetooth.settleBeforeFirstStep)
            let controller = self.controller
            try await waitUntil("车机给了热点，等手机连上去", file: file, line: line) {
                await controller.snapshot.session?.phase == .waitingForLink
            }
        }

        /// 要到热点之后留着的那条蓝牙连接，车机那一头断了（人走远了、车机下了电）。
        func theCarDropsTheBluetoothLink() {
            links.now.last?.send(.closed(.peerClosed))
        }

        /// 连接器新建的那条通道没连上车机（听到了、连不上）。
        func theNewestLinkFailsToConnect() {
            links.now.last?.send(.connecting)
            links.now.last?.send(.closed(.connectFailed))
        }

        /// 听的那一圈走着的时候时间过去这么多秒（两只钟一起走）。拨之前、拨之后都等它报来的那几声被办完。
        func passWhileListening(
            seconds: Int, file: StaticString = #filePath, line: UInt = #line
        ) async throws {
            let listening = self.listening
            try await waitUntil("听的那一圈报来的都办完了", file: file, line: line) { listening.isCaughtUp }
            idle(seconds: seconds)
            try await waitUntil("钟拨过之后报来的都办完了", file: file, line: line) { listening.isCaughtUp }
        }

        /// 手机离开了车机的网（人下了车），那张网断开的那两三秒也过去了：网络上找到过的那几行（试连到的那一行
        /// 也在里面）不在清单里了。
        func thePhoneLeaves(file: StaticString = #filePath, line: UInt = #line) async throws {
            addresses.set([])
            monitor.recheck()
            await controller.refreshLocalAddresses()
            idle(seconds: 3)
            let controller = self.controller
            try await waitUntil("那张网上找到过的都不在清单里了", file: file, line: line) {
                await controller.snapshot.receivers.rows.isEmpty
            }
        }

        /// 手机连上了这台车机的热点（不给就是头一台）；车机不宣告，等满了才对它多半在的地址试连。
        func thePhoneJoinsAndTheSilentCarIsProbed(
            _ car: Car? = nil, file: StaticString = #filePath, line: UInt = #line
        ) async throws {
            let mark = clock.scheduledCount
            let joinedBefore = stages.filter { $0 == "wifi_joined" }.count
            addresses.set([(car ?? cars[0]).phoneOnItsNetwork])
            monitor.recheck()
            await controller.refreshLocalAddresses()
            try await waitUntil("手机连上了车机的网，在找车机", file: file, line: line) { [self] in
                stages.filter { $0 == "wifi_joined" }.count == joinedBefore + 1
            }
            let waiting = await clock.newTimer(since: mark, lasting: CastController.bluetoothProbeAfter)
            XCTAssertTrue(waiting, "浏览没报：挂着试连的那只闹钟", file: file, line: line)
            clock.advance(by: CastController.bluetoothProbeAfter)
        }

        /// 等到出画面（内容源的画面由这里一帧一帧给）。
        func untilThePicture(_ what: String, file: StaticString = #filePath, line: UInt = #line)
            async throws
        {
            let (controller, source) = (self.controller, self.source)
            try await waitUntil(what, file: file, line: line) {
                source.emitVideo()
                if case .streaming? = await controller.snapshot.session?.phase { return true }
                return false
            }
        }

        /// 没在投的时候时间过去这么久：两只钟一起走。
        func idle(minutes: Int) { idle(seconds: minutes * 60) }

        func idle(seconds: Int) {
            wall.change { $0.addTimeInterval(Double(seconds)) }
            clock.advance(by: .seconds(Int64(seconds)))
        }

        /// 这台车机单独在跟前的时候用一次：从「蓝牙里听到的」那一组点的（还认不出是哪一台，不点名），车机给了
        /// 热点，手机连上去，试连找到它，出画面、热点存完；点停止，人下车（手机离开它的网，留着的那条蓝牙连接由
        /// 车机那一头断了）。
        func useOnce(_ car: Car, file: StaticString = #filePath, line: UInt = #line) async throws {
            let savedBefore = notes.notes(about: "ble.cast.saved").count
            nearby.change { $0 = [car] }
            try await tapTheCarHeardOverBluetooth(file: file, line: line)
            XCTAssertNil(namedStarts.last ?? nil, "还认不出是哪一台：不点名", file: file, line: line)
            try await thePhoneJoinsAndTheSilentCarIsProbed(car, file: file, line: line)
            try await untilThePicture("\(car.identity.name)出画面了", file: file, line: line)
            try await waitUntil("\(car.identity.name)给的热点存完了", file: file, line: line) { [self] in
                notes.notes(about: "ble.cast.saved").count == savedBefore + 1
            }
            await controller.stopCasting()
            try await thePhoneLeaves(file: file, line: line)
            theCarDropsTheBluetoothLink()
        }

        /// 这台车机名下此刻记着的蓝牙记号。
        func marksOnRecord(for car: Car) -> BluetoothCarMarks? {
            store.data(forKey: BluetoothCarConnector.marksKeyPrefix + car.key).flatMap {
                try? JSONDecoder().decode(BluetoothCarMarks.self, from: $0)
            }
        }

        /// 控制器自己经蓝牙向车机要过几回（`cast.auto.ask state=started`）。
        var automaticAsks: Int {
            notes.notes(about: "cast.auto.ask").filter { $0["state"] == "started" }.count
        }

        /// 听的那一圈听满一段的工夫过去（两只钟一起走）。拨之前、拨之后都等它报来的那几声被办完。
        func onePartPasses(file: StaticString = #filePath, line: UInt = #line) async throws {
            let listening = self.listening
            try await waitUntil("听的那一圈报来的都办完了", file: file, line: line) { listening.isCaughtUp }
            wall.change { $0.addTimeInterval(Double(BluetoothSurveyPlanner.seconds)) }
            clock.advance(by: .seconds(Int64(BluetoothSurveyPlanner.seconds)))
            try await waitUntil("新的一段报来的都办完了", file: file, line: line) { listening.isCaughtUp }
        }
    }

    /// 头一趟：蓝牙里听到车机、点了，车机给了热点，手机连上去，车机在那张网上不宣告——试连找到它，握手里它报了
    /// 自己的编号：记下的是那台真车（上次用的、名下存着热点、蓝牙的记号对上了），清单里它一行。下一回它照常
    /// 宣告了：就是上次用的那一台，自己连上，清单里还是一行。再往后人不在车上、蓝牙里听到它：认得出，落在它
    /// 那一行上，不另起一行。
    func testACarThatNeverAnnouncesItselfIsRememberedAsTheCarItSaysItIs() async throws {
        let chain = Chain()
        defer { chain.monitor.stop() }
        let controller = chain.controller
        await controller.startDiscovery()

        try await chain.tapTheCarHeardOverBluetooth()
        try await chain.thePhoneJoinsAndTheSilentCarIsProbed()
        try await chain.untilThePicture("试连找到了车机，出画面了")
        XCTAssertTrue(chain.stages.contains("probe_started"), "\(chain.stages)")
        // 车机给的热点是另起的一下往库里写的，出画面时不一定写完了：等那一笔记录。
        try await waitUntil("车机给的热点存完了") { chain.notes.notes(about: "ble.cast.saved").count == 1 }

        var snapshot = await controller.snapshot
        XCTAssertEqual(snapshot.session?.peer.id, "\(Car.wagon.gateway):10930", "投的就是试连到的那个地址")
        XCTAssertEqual(snapshot.session?.peer.identity, chain.identity.announcedHUID, "握手里报了编号：认成那台车机")
        XCTAssertEqual(snapshot.lastReceiver?.identity, chain.identity.announcedHUID, "出了画面：记成上次用的")
        XCTAssertEqual(snapshot.cars.map(\.id), [chain.carKey], "清单里它一行，不另有一行地址")
        XCTAssertEqual(snapshot.cars.first?.remembered, true)
        XCTAssertEqual(snapshot.cars.first?.activity, .session(.hotspotFromBluetooth))
        XCTAssertEqual(
            chain.vault.summaries()[chain.carKey], CarWiFiSummary(networkName: "Car-AP", hasPassword: true),
            "车机在蓝牙里给的热点记到它名下")
        XCTAssertTrue(
            chain.notes.notes(about: "ble.connect").contains { $0["state"] == "confirmed" },
            "蓝牙那一头照它对了记号")
        XCTAssertNotNil(
            chain.store.data(forKey: BluetoothCarConnector.marksKeyPrefix + chain.carKey), "记号记在它名下")
        let everything = chain.notes.notes.flatMap { $0.fields.map(\.value) }.joined(separator: " ")
        XCTAssertFalse(everything.contains(chain.identity.serial), "出厂编号的原文不进记录")
        XCTAssertEqual(chain.starts, ["user"])
        await controller.stopCasting()

        // 下一回（点了停止的十分钟过了），车机照常在这张网上宣告：它是上次用的那一台，自己连上。
        chain.idle(minutes: 11)
        chain.directory.publish(
            ServiceInstance(
                id: Chain.service, addresses: [Car.wagon.gateway], port: 49850,
                txt: chain.identity.announcement()))
        try await waitUntil("它宣告了：自己连上") { chain.starts == ["user", "auto"] }
        try await chain.untilThePicture("自己连上的那一次出画面了")
        snapshot = await controller.snapshot
        XCTAssertEqual(snapshot.session?.peer.identity, chain.identity.announcedHUID)
        XCTAssertEqual(snapshot.cars.map(\.id), [chain.carKey], "还是一行")
        XCTAssertEqual(snapshot.cars.first?.activity, .session(.presentNetwork))
        await controller.stopCasting()

        // 人下了车（车机不在网络上了，手机离开它的网），再往后蓝牙里听到它：认得出是它，落在它那一行上。
        chain.directory.withdraw(Chain.service)
        try await chain.thePhoneLeaves()
        try await waitUntil("车机不在网络上了") { await controller.snapshot.cars.first?.found == [] }
        await controller.bluetoothListening(.partBegan)
        await controller.bluetoothListening(.heard(chain.identity.heard))
        snapshot = await controller.snapshot
        XCTAssertEqual(snapshot.cars.map(\.id), [chain.carKey], "认出来了：不另起一行")
        XCTAssertEqual(snapshot.cars.first?.found, .bluetooth)
        // 换一台没见过的在广播：认不出，另占一行。
        await controller.bluetoothListening(.heard(VirtualCarIdentity.camper.heard))
        snapshot = await controller.snapshot
        XCTAssertEqual(
            snapshot.cars.map(\.id).sorted(),
            [CarEntry.bluetoothIDPrefix + VirtualCarIdentity.camper.bluetoothDevice, chain.carKey].sorted())
        await controller.applicationDidEnterBackground()
    }

    /// 头一趟是点了才连的，连成了蓝牙那一头记下了它的记号。下一回上车：App 在前台听着，车机上了电开始广播——
    /// 认得出是它，不等人点，自己经蓝牙向它要热点、连上去、找到它、投上。听的那一头是照规矩一段一段走的那
    /// 一圈，不是用例手递的。
    func testTheNextTimeTheCarIsHeardItIsCastToWithoutATap() async throws {
        let chain = Chain()
        defer { chain.monitor.stop() }
        let controller = chain.controller
        await controller.startDiscovery()
        try await chain.tapTheCarHeardOverBluetooth()
        try await chain.thePhoneJoinsAndTheSilentCarIsProbed()
        try await chain.untilThePicture("头一趟出画面了")
        await controller.stopCasting()

        // 人下了车：手机离开了车机的网，蓝牙里留着的那条连接也由车机那一头断了。过了点停止的十分钟。
        try await chain.thePhoneLeaves()
        chain.theCarDropsTheBluetoothLink()
        chain.idle(minutes: 11)

        // 下一回：App 在前台，听着，还没有车机在广播。
        let listening = chain.startListening()
        defer { listening.forEach { $0.cancel() } }
        chain.listening.cameToFront()
        try await waitUntil("听上了") { chain.listening.isListening && chain.listening.isCaughtUp }
        var snapshot = await controller.snapshot
        XCTAssertEqual(snapshot.carSearch.bluetooth.state, .searching)
        XCTAssertNil(snapshot.session)
        XCTAssertEqual(chain.starts, ["user"])

        // 车机上了电：听到了，认得出，自己去向它要热点（连接器新建了一条通道）。
        let linksBefore = chain.linkCount
        let mark = chain.clock.scheduledCount
        chain.air.advertise(chain.identity.heard)
        try await waitUntil("听到了认得出的车机：自己去要热点") { chain.linkCount == linksBefore + 1 }
        XCTAssertEqual(chain.namedStarts.last, "1", "认得出是哪一台：去连的那一下点了名")
        try await chain.theNewestLinkOpensAndTheCarGivesItsHotspot(since: mark)
        try await chain.thePhoneJoinsAndTheSilentCarIsProbed()
        try await chain.untilThePicture("听到之后自己投上了")

        XCTAssertEqual(chain.starts, ["user", "heard"], "这一次是蓝牙听到起的头")
        snapshot = await controller.snapshot
        XCTAssertEqual(snapshot.session?.peer.identity, chain.identity.announcedHUID)
        XCTAssertEqual(snapshot.cars.map(\.id), [chain.carKey], "还是它那一行")
        XCTAssertEqual(snapshot.cars.first?.activity, .session(.hotspotFromBluetooth))
        try await waitUntil("投着的时候不听") { chain.listening.isCaughtUp && !chain.listening.isListening }
        await controller.stopCasting()
        await controller.applicationDidEnterBackground()
    }

    /// 在车上点了停止，人没走远，蓝牙里一直听得到它。一直留在前台的那一段不自己去要；切到别的 App 再回来
    /// （还不到十分钟）：点开 App 就照常自动连——又听到它，自己去要热点、连上、投上。
    func testAfterAStopComingBackToTheAppLetsTheHeardCarBeCastToAgain() async throws {
        let chain = Chain()
        defer { chain.monitor.stop() }
        let controller = chain.controller
        await controller.startDiscovery()
        try await chain.useOnce(.wagon)

        // 留在前台，听着，它在广播、认得出：点了停止的十分钟里不自己去要。
        let listening = chain.startListening()
        defer { listening.forEach { $0.cancel() } }
        chain.air.advertise(chain.identity.heard)
        chain.listening.cameToFront()
        try await chain.onePartPasses()
        try await chain.onePartPasses()
        XCTAssertEqual(chain.automaticAsks, 0, "一直留在前台：点了停止的十分钟里不自己去要")
        let heard = await controller.snapshot.cars.first?.found
        XCTAssertEqual(heard, .bluetooth, "认得出是它")

        // 切到别的 App 一分钟，再回来。
        await chain.theAppGoesToTheBackground()
        chain.idle(seconds: 60)
        let linksBefore = chain.linkCount
        let mark = chain.clock.scheduledCount
        await chain.theAppComesBackToTheFront()
        try await waitUntil("回到前台又听到它：自己去要热点") { chain.linkCount == linksBefore + 1 }
        XCTAssertEqual(
            chain.notes.notes(about: "cast.auto.released").last?["by"], "foreground",
            "回到前台的那一下把「先不自动连」放开了")
        try await chain.theNewestLinkOpensAndTheCarGivesItsHotspot(since: mark)
        try await chain.thePhoneJoinsAndTheSilentCarIsProbed()
        try await chain.untilThePicture("回来之后自己投上了")
        XCTAssertEqual(chain.starts, ["user", "heard"])
        await controller.stopCasting()
        await controller.applicationDidEnterBackground()
    }

    /// 用过的车机，蓝牙里听到它，App 自己去要热点，头一回蓝牙没连上：不停在「没成、等人点」，隔 5 秒自己再要
    /// 一遍；这一回要到了，手机连上去、找到它、投上。等着再试的那 5 秒里又听到它，不另起一回。
    func testAnAskThatDidNotReachTheCarIsMadeAgainByItselfAndThenCasts() async throws {
        let chain = Chain()
        defer { chain.monitor.stop() }
        let controller = chain.controller
        await controller.startDiscovery()
        try await chain.useOnce(.wagon)
        chain.idle(minutes: 11)

        let listening = chain.startListening()
        defer { listening.forEach { $0.cancel() } }
        chain.listening.cameToFront()
        let linksAtFirst = chain.linkCount
        chain.air.advertise(chain.identity.heard)
        try await waitUntil("听到了认得出的车机：自己去要热点") { chain.linkCount == linksAtFirst + 1 }
        XCTAssertEqual(chain.automaticAsks, 1)

        // 蓝牙没连上：排了 5 秒后再要，这当中不算在投、接着听。
        chain.theNewestLinkFailsToConnect()
        try await waitUntil("没要到：排了再试") {
            chain.notes.notes(about: "cast.retry").contains {
                $0["state"] == "scheduled" && $0["why"] == "bluetooth"
            }
        }
        try await waitUntil("等着再试的时候接着听") { chain.listening.isListening }
        var snapshot = await controller.snapshot
        XCTAssertNil(snapshot.session)
        XCTAssertEqual(snapshot.cars.map(\.id), [chain.carKey], "还是它那一行")

        // 5 秒到了：自己再要一遍（这当中又听到过它，没有另起一回）。这一回要到了。
        let mark = chain.clock.scheduledCount
        try await chain.passWhileListening(seconds: 5)
        try await waitUntil("隔了 5 秒：自己再要一遍") { chain.linkCount == linksAtFirst + 2 }
        XCTAssertEqual(chain.automaticAsks, 2, "一共要了两回")
        XCTAssertEqual(chain.namedStarts.suffix(2), ["1", "1"], "两回都点了名")
        try await chain.theNewestLinkOpensAndTheCarGivesItsHotspot(since: mark)
        try await chain.thePhoneJoinsAndTheSilentCarIsProbed()
        try await chain.untilThePicture("再要的那一回投上了")

        snapshot = await controller.snapshot
        XCTAssertEqual(snapshot.session?.peer.identity, chain.identity.announcedHUID)
        XCTAssertEqual(snapshot.cars.map(\.id), [chain.carKey])
        XCTAssertEqual(chain.starts.count, 2, "头一趟一次、这一回一次：\(chain.starts)")
        await controller.stopCasting()
        await controller.applicationDidEnterBackground()
    }

    /// 两台用过的车并排停着，蓝牙里都听得到，通道先听到的是另一台（它还是上次用的那一台）。用户在表里点的是
    /// 宽屏车机：经蓝牙去要热点的那一下点了名，连的就是宽屏车机，取回来的是它的热点，手机连上去找到的、投上的
    /// 是它；另一台名下存着的热点不动。
    func testWithTwoCarsInRangeTheOneTappedIsTheOneAskedAndCastTo() async throws {
        let (wagon, camper) = (Car.wagon, Car.camper)
        let chain = Chain(cars: [wagon, camper])
        defer { chain.monitor.stop() }
        let controller = chain.controller
        await controller.startDiscovery()

        // 两台各用过一次（各自单独在跟前的时候连的，蓝牙那一头各记下了记号），后用的是旅行车。
        try await chain.useOnce(wagon)
        chain.idle(minutes: 11)
        try await chain.useOnce(camper)
        chain.idle(minutes: 11)
        var snapshot = await controller.snapshot
        XCTAssertEqual(snapshot.lastReceiver?.identity, camper.identity.announcedHUID, "前提：上次用的是旅行车")
        XCTAssertEqual(snapshot.cars.map(\.id).sorted(), [wagon.key, camper.key].sorted(), "前提：两台各一行")
        let saved = [
            wagon.key: CarWiFiSummary(networkName: wagon.hotspotName, hasPassword: true),
            camper.key: CarWiFiSummary(networkName: camper.hotspotName, hasPassword: true),
        ]
        XCTAssertEqual(chain.vault.summaries(), saved, "前提：各自的热点记在各自名下")
        // 旅行车那一行此刻说的是它自己上一趟怎么收的（点了停止）。
        let camperBefore = snapshot.cars.first { $0.id == camper.key }?.activity

        // 两台并排，通道先听到的是旅行车。用户点表里的宽屏车机。
        chain.nearby.change { $0 = [camper, wagon] }
        chain.connector.heard(name: camper.identity.name)
        let linksBefore = chain.linkCount
        let mark = chain.clock.scheduledCount
        await controller.cast(toCar: wagon.key)
        try await waitUntil("经蓝牙去向车机要热点") { chain.linkCount == linksBefore + 1 }
        XCTAssertEqual(chain.namedStarts.last, "1", "知道要的是哪一台：点了名")
        XCTAssertEqual(chain.newestLinkIsTo, wagon.identity, "连的是点的那一台，不是先听到的那一台")
        // 蓝牙那几步挂在点的那一台名下，不落到上次用的那一台，也不另起一行暂定的车机。
        try await waitUntil("蓝牙那几步挂在点的那一台名下") {
            let tapped = await controller.snapshot.cars.first { $0.id == wagon.key }
            if case .bluetooth? = tapped?.activity { return true }
            return false
        }
        snapshot = await controller.snapshot
        XCTAssertEqual(snapshot.cars.map(\.id).sorted(), [wagon.key, camper.key].sorted())
        XCTAssertEqual(snapshot.cars.first { $0.id == camper.key }?.activity, camperBefore, "另一台那一行没动")
        try await chain.theNewestLinkOpensAndTheCarGivesItsHotspot(since: mark)
        // 车机给了热点、等手机连上去：这一次投屏也在点的那一台名下。
        snapshot = await controller.snapshot
        XCTAssertEqual(snapshot.cars.map(\.id).sorted(), [wagon.key, camper.key].sorted())
        let tapped = snapshot.cars.first { $0.id == wagon.key }?.activity
        if case .joiningHotspot? = tapped {
        } else {
            XCTFail("这一次投屏（等手机连上它的热点）在点的那一台名下：\(String(describing: tapped))")
        }
        // 新的一次投屏开始了，另一台上一趟怎么收的那一句翻篇；这一次的没有哪一样落到它名下。
        XCTAssertEqual(snapshot.cars.first { $0.id == camper.key }?.activity, CarActivity.none)
        try await chain.thePhoneJoinsAndTheSilentCarIsProbed(wagon)
        try await chain.untilThePicture("投上了点的那一台")

        snapshot = await controller.snapshot
        XCTAssertEqual(snapshot.session?.peer.id, "\(wagon.gateway):10930")
        XCTAssertEqual(snapshot.session?.peer.identity, wagon.identity.announcedHUID, "投上的是点的那一台")
        XCTAssertEqual(snapshot.lastReceiver?.identity, wagon.identity.announcedHUID)
        XCTAssertEqual(chain.vault.summaries(), saved, "两台名下存着的热点都没串")
        await controller.stopCasting()
        await controller.applicationDidEnterBackground()
    }

    /// 刚停了投屏、人下了车：手机离开了车机的网，可那张网还没算断的那两三秒里，试连到的那一行（没有身份）还在
    /// 清单里、并在这台车机名下。这时点它那一行：那一行已经够不着了，照「它没在网络上」办，认的是这台车机
    /// 自己——名下存着热点的带着它去连；没存着的经蓝牙去要，那一下点着名（旁边另有一台车机在广播也不会连到
    /// 那一台）。照那一行没身份的样子去办的话：存着的热点用不上、经蓝牙去要也不点名，红。
    func testTappingTheCarRightAfterThePhoneLeftItsNetworkIsStillAboutThatCar() async throws {
        for hotspotOnRecord in [true, false] {
            let wagon = Car.wagon
            let chain = Chain(cars: [wagon])
            defer { chain.monitor.stop() }
            let controller = chain.controller
            await controller.startDiscovery()
            chain.nearby.change { $0 = [wagon] }
            try await chain.tapTheCarHeardOverBluetooth()
            try await chain.thePhoneJoinsAndTheSilentCarIsProbed(wagon)
            try await chain.untilThePicture("出画面了")
            try await waitUntil("车机给的热点存完了") { chain.notes.notes(about: "ble.cast.saved").count == 1 }
            await controller.stopCasting()
            if !hotspotOnRecord { try chain.vault.clear(for: wagon.key) }

            // 人下了车：手机离开了它的网（那两三秒还没过去）。
            chain.addresses.set([])
            chain.monitor.recheck()
            await controller.refreshLocalAddresses()
            let leaving = await controller.snapshot
            XCTAssertEqual(leaving.receivers.rows.map(\.peer.identity), [nil], "前提：试连到的那一行还在清单里，没有身份")
            XCTAssertNotNil(leaving.cars.first { $0.id == wagon.key }?.receiver, "前提：它并在这台车机名下")

            let startsBefore = chain.namedStarts.count
            await controller.cast(toCar: wagon.key)
            if hotspotOnRecord {
                try await waitUntil("带着它名下存着的热点去连") {
                    await controller.snapshot.session?.phase == .waitingForLink
                }
                let joining = await controller.snapshot.cars.first { $0.id == wagon.key }?.activity
                if case .joiningHotspot(_, _, .saved)? = joining {
                } else {
                    XCTFail("这一次投屏在它名下、用的是存着的热点：\(String(describing: joining))")
                }
                XCTAssertEqual(chain.namedStarts.count, startsBefore, "存着热点、蓝牙里没听到它：不经蓝牙")
            } else {
                try await waitUntil("经蓝牙去向车机要热点") { chain.namedStarts.count == startsBefore + 1 }
                XCTAssertEqual(chain.namedStarts.last, "1", "知道要的是哪一台：点了名")
            }
            await controller.stopCasting()
            await controller.applicationDidEnterBackground()
        }
    }

    /// 只有一台车。上一趟经蓝牙连成过、记下了它的记号；之后两样记号都变了（手机给这台设备换了标识、车机换了
    /// 广播里的内容），蓝牙里它成了一台认不出的。用户点它那一行：点了名的那一台没听到，听到的恰好一台认不出的
    /// ——这一回听的工夫到头，照老样子连它，要到热点、投上，新记号记到这台车机名下。下一回再听到它：认得出，
    /// 自己去要，点着名，连的就是它。
    func testACarWhoseBluetoothMarksChangedIsStillReachedAndIsKnownAgainNextTime() async throws {
        let wagon = Car.wagon
        let chain = Chain(cars: [wagon])
        defer { chain.monitor.stop() }
        let controller = chain.controller
        await controller.startDiscovery()
        try await chain.useOnce(wagon)
        chain.idle(minutes: 11)
        XCTAssertEqual(chain.marksOnRecord(for: wagon), wagon.identity.marks, "前提：记着的是原来那两样")

        // 两样记号都变了。蓝牙里听到一台像车机的（认不出是它），用户点表里它那一行。
        let changed = wagon.withBluetoothMarks(device: "sha256:77aa88bb", advertisement: "salted:99cc00dd")
        chain.nearby.change { $0 = [changed] }
        chain.connector.heard(name: changed.identity.name)
        let linksBefore = chain.linkCount
        await controller.cast(toCar: wagon.key)
        try await waitUntil("经蓝牙去向车机要热点") { chain.linkCount == linksBefore + 1 }
        XCTAssertEqual(chain.namedStarts.last, "1", "点了名（照记着的那两样）")
        XCTAssertTrue(chain.newestLinkStandsIn, "点名的那一台没听到，恰好听到一台认不出的：退到它")
        // 真通道要等这一回听的工夫到头才连退到的那一台。
        chain.idle(seconds: BluetoothSurveyPlanner.seconds)
        let mark = chain.clock.scheduledCount
        try await chain.theNewestLinkOpensAndTheCarGivesItsHotspot(since: mark)
        try await chain.thePhoneJoinsAndTheSilentCarIsProbed(wagon)
        try await chain.untilThePicture("退到的那一台就是它：投上了")
        try await waitUntil("新的两样记到它名下") { chain.marksOnRecord(for: wagon) == changed.identity.marks }
        XCTAssertTrue(
            chain.notes.notes(about: "ble.connect").contains { $0["state"] == "stood_in" },
            "连上的不是记号对得上的那一台：记了一笔")
        let snapshot = await controller.snapshot
        XCTAssertEqual(snapshot.session?.peer.identity, wagon.identity.announcedHUID)
        XCTAssertEqual(snapshot.cars.map(\.id), [wagon.key], "还是它那一行")
        await controller.stopCasting()
        try await chain.thePhoneLeaves()
        chain.theCarDropsTheBluetoothLink()
        chain.idle(minutes: 11)

        // 下一回：听的那一圈听到它（新的那两样），认得出，自己去要——点着名，连的就是它，不用再退。
        let listening = chain.startListening()
        defer { listening.forEach { $0.cancel() } }
        chain.listening.cameToFront()
        let linksNextTime = chain.linkCount
        let markNextTime = chain.clock.scheduledCount
        chain.air.advertise(changed.identity.heard)
        try await waitUntil("认得出了：自己去要热点") { chain.linkCount == linksNextTime + 1 }
        XCTAssertEqual(chain.namedStarts.last, "1")
        XCTAssertFalse(chain.newestLinkStandsIn, "这一回连的就是点名的那一台")
        try await chain.theNewestLinkOpensAndTheCarGivesItsHotspot(since: markNextTime)
        try await chain.thePhoneJoinsAndTheSilentCarIsProbed(wagon)
        try await chain.untilThePicture("自己投上了")
        XCTAssertEqual(chain.starts.last, "heard")
        await controller.stopCasting()
        await controller.applicationDidEnterBackground()
    }

    /// 两台用过的车。点的那一台（宽屏车机）记号变了、认不出；旁边另一台记着的车（旅行车）在广播。点了名的那
    /// 一台没听到，旁边有另一台记着的车：不连它（点乙不连到甲），也不退到那台认不出的；蓝牙这一回照「没听到
    /// 车机」收场，接着带着宽屏车机名下存着的热点去连，投上的是它。
    func testWithAnotherKnownCarNearbyTheNamedAskNeitherTakesItNorFallsBack() async throws {
        let (wagon, camper) = (Car.wagon, Car.camper)
        let chain = Chain(cars: [wagon, camper])
        defer { chain.monitor.stop() }
        let controller = chain.controller
        await controller.startDiscovery()
        try await chain.useOnce(wagon)
        chain.idle(minutes: 11)
        try await chain.useOnce(camper)
        chain.idle(minutes: 11)

        let changed = wagon.withBluetoothMarks(device: "sha256:77aa88bb", advertisement: "salted:99cc00dd")
        chain.nearby.change { $0 = [camper, changed] }
        chain.connector.heard(name: camper.identity.name)
        let linksBefore = chain.linkCount
        await controller.cast(toCar: wagon.key)
        try await waitUntil("经蓝牙去向车机要热点") { chain.linkCount == linksBefore + 1 }
        XCTAssertEqual(chain.namedStarts.last, "1")
        XCTAssertNil(chain.newestLinkIsTo, "另一台记着的车在旁边：不连它，也不退到那台认不出的")

        // 听的工夫到头：蓝牙这一回照「没听到车机」收场；带着它名下存着的热点去连。
        chain.idle(seconds: BluetoothSurveyPlanner.seconds)
        chain.theNewestLinkHearsNoCar()
        try await waitUntil("带着它名下存着的热点去连") {
            await controller.snapshot.session?.phase == .waitingForLink
        }
        XCTAssertTrue(
            chain.notes.notes(about: "cast.join").contains {
                $0["state"] == "saved" && $0["after"] == "bluetooth_carNotHeard"
            })
        try await chain.thePhoneJoinsAndTheSilentCarIsProbed(wagon)
        try await chain.untilThePicture("投上的是点的那一台")
        let snapshot = await controller.snapshot
        XCTAssertEqual(snapshot.session?.peer.identity, wagon.identity.announcedHUID)
        XCTAssertFalse(chain.notes.notes(about: "ble.connect").contains { $0["state"] == "stood_in" })
        XCTAssertEqual(chain.marksOnRecord(for: camper), camper.identity.marks, "另一台记着的记号没动")
        await controller.stopCasting()
        await controller.applicationDidEnterBackground()
    }

    /// 两台用过的车并排停着，上一趟开的是旅行车，刚点了停止。App 在前台一段一段听着，两台都听得到、都认得出
    /// （每一段先听到的是宽屏车机）：点了停止的十分钟里哪一台都不自己连；满了十分钟的那一段，两台都该连——
    /// 自己去连的是上次用的旅行车，点着名，没连到先听到的那一台。
    func testWithTwoCarsHeardTheLastUsedOneIsCastToByItselfOnceTenMinutesAreUp() async throws {
        let (wagon, camper) = (Car.wagon, Car.camper)
        let chain = Chain(cars: [wagon, camper])
        defer { chain.monitor.stop() }
        let controller = chain.controller
        await controller.startDiscovery()
        try await chain.useOnce(wagon)
        chain.idle(minutes: 11)
        try await chain.useOnce(camper)
        XCTAssertEqual(chain.starts, ["user", "user"])

        // 刚点了停止、下了车（手机断开那张网的那 3 秒过去了）。两台并排，都在广播。
        chain.nearby.change { $0 = [wagon, camper] }
        chain.air.advertise(wagon.identity.heard)
        chain.air.advertise(camper.identity.heard)
        let listening = chain.startListening()
        defer { listening.forEach { $0.cancel() } }
        chain.listening.cameToFront()
        try await waitUntil("听上了，两台都认出来了") {
            guard chain.listening.isCaughtUp else { return false }
            return await controller.snapshot.cars.map(\.found) == [.bluetooth, .bluetooth]
        }
        XCTAssertEqual(chain.automaticAsks, 0, "点了停止的十分钟里：不自己去连")

        // 一段一段听下去，到控制器自己去向车机要为止。一段 15 秒：听完第 39 段是点停止之后 588 秒，听完第 40 段
        // 是 603 秒。
        let linksBefore = chain.linkCount
        var mark = chain.clock.scheduledCount
        var partsPassed = 0
        while chain.automaticAsks == 0, partsPassed < 45 {
            mark = chain.clock.scheduledCount
            try await chain.onePartPasses()
            partsPassed += 1
        }
        XCTAssertEqual(partsPassed, 40, "不到十分钟不连，满了十分钟的那一段就连")
        try await waitUntil("自己经蓝牙去向车机要热点") { chain.linkCount == linksBefore + 1 }
        XCTAssertEqual(chain.namedStarts.last, "1", "点了名")
        XCTAssertEqual(chain.newestLinkIsTo, camper.identity, "两台都该连：连的是上次用的那一台，不是先听到的")
        try await chain.theNewestLinkOpensAndTheCarGivesItsHotspot(since: mark)
        try await chain.thePhoneJoinsAndTheSilentCarIsProbed(camper)
        try await chain.untilThePicture("自己投上了上次用的那一台")

        XCTAssertEqual(chain.starts, ["user", "user", "heard"])
        let snapshot = await controller.snapshot
        XCTAssertEqual(snapshot.session?.peer.identity, camper.identity.announcedHUID)
        await controller.stopCasting()
        await controller.applicationDidEnterBackground()
    }
}
