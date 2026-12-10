import CastLinkCore
import CastLinkPorts
import CastLinkPresentation
import EasyConnSink
import Foundation
import Simulation
import XCTest

@testable import CastLinkAppCore

/// 首页那张车机表，蓝牙听车机的那一圈接上之后照时间走：虚拟钟 → 仿真里照规矩一段一段听的那一圈
/// （`VirtualBluetoothListening`）→ 真的蓝牙连接器 + 真的控制器 → 界面的替身（`HomeCarTableScreen`，订着控制器
/// 的快照和连接器往外报的两条流）→ 画出来的那张表。字照界面上的原文钉。
///
/// 单样的规矩各有各的用例（控制器里听到的那张表在 `BluetoothCarsInListTests`，表上每一组写什么在
/// `CarTableTests`，那一圈自己在 `VirtualBluetoothListeningTests`）。这里看连起来之后人眼前的样子：车机什么时候
/// 亮起来、隔一段没听到会不会闪、不再广播多久才落回去、蓝牙关了开了、切到后台再回来、开着两个小时、
/// 「自动连接」开着时 App 自己去要的那一段。
final class HomeCarTableWhileListeningTests: XCTestCase {
    private static let easyConn = SinkID("easyconn.reverse")
    private static let atHome = LocalAddress(interfaceName: "en0", address: "192.168.1.23", prefixLength: 24)
    /// 没搜到的那一段下面只说一遍的那一句（蓝牙用得上时）。
    private static let hint = "请在车机上打开投屏应用，并让手机靠近车机。"
    /// 听的那一圈一段多少秒。
    private static let part = BluetoothSurveyPlanner.seconds

    /// 两台都没搜到、还不到说「未发现」的时候。
    private static let nothingYet = [
        "旅行车｜上次连接｜灰｜无图标｜开始投屏｜",
        "宽屏车机｜未在投屏｜灰｜无图标｜开始投屏｜",
    ]
    /// 两路都找过了，两台都没搜到。
    private static let neitherFound = [
        "旅行车｜上次连接 · 未发现｜灰｜无图标｜开始投屏｜",
        "宽屏车机｜未发现｜灰｜无图标｜开始投屏｜" + hint,
    ]
    /// 蓝牙里听到了宽屏车机；另一台找过了、没搜到。
    private static let wagonHeard = [
        "宽屏车机｜蓝牙已发现｜绿点｜蓝牙｜开始投屏｜",
        "旅行车｜上次连接 · 未发现｜灰｜无图标｜开始投屏｜" + hint,
    ]

    /// 一行里去掉「绿点 / 灰」那一格。
    private static func withoutTheDot(_ line: String) -> String {
        var fields = line.split(separator: "｜", omittingEmptySubsequences: false)
        fields.remove(at: 2)
        return fields.joined(separator: "｜")
    }

    private static func peer(_ identity: VirtualCarIdentity, at address: String) -> DiscoveredPeer {
        DiscoveredPeer(
            id: "\(address):10930", name: identity.name, sinkID: easyConn, identity: identity.announcedHUID)
    }
    private static let wagon = peer(.wagon, at: "192.168.43.77")
    private static let camper = peer(.camper, at: "192.168.50.77")

    private final class Box<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Value
        init(_ value: Value) { self.value = value }
        var now: Value { lock.withLock { value } }
        func change(_ work: (inout Value) -> Void) { lock.withLock { work(&value) } }
    }

    /// 这里没有哪一次投得起来：内容源只是占个位置。
    private final class IdleSource: ProjectionSource, @unchecked Sendable {
        let id = SourceID("synthetic.idle")
        let capabilities = SourceCapabilities(
            codecs: [.h264], maxWidth: 3840, maxHeight: 2160, maxFPS: 60, providesAudio: false)
        func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
            AsyncStream { $0.finish() }
        }
        func inject(_ event: InputEvent) async {}
        func stop() async {}
    }

    /// 蓝牙通道的替身：建了，车机那一头什么都不答。用例看的是「正办着」的那一段屏上的样子。
    private final class QuietLink: BluetoothCarLink, @unchecked Sendable {
        private let report = Box<(@Sendable (BluetoothCarLinkEvent) -> Void)?>(nil)
        func reports(to report: @escaping @Sendable (BluetoothCarLinkEvent) -> Void) {
            self.report.change { $0 = report }
        }
        func send(_ event: BluetoothCarLinkEvent) { report.now?(event) }
        func write(_ chunk: Data, done: @escaping @Sendable (Bool) -> Void) { done(true) }
        func close() {}
    }

    private final class NoReplies: BluetoothProbeReader {
        func received(_ chunk: Data) -> [BluetoothProbeReply] { [] }
    }

    /// 一部手机，App 开在前台。用过两台车：旅行车是上次用的那一台，宽屏车机是更早用过的。宽屏车机经蓝牙连成过
    /// （名下记着它的蓝牙记号，听到了认得出）；旅行车名下没有记号。
    private final class Stage: @unchecked Sendable {
        let clock = VirtualClock()
        let wall = Box(Date(timeIntervalSince1970: 1_800_000_000))
        let directory = InMemoryServiceDirectory()
        let notes = RecordingNotes()
        let addresses: VirtualLocalAddresses
        let controller: CastController
        let connector: BluetoothCarConnector
        let air = VirtualBluetoothAir()
        let listening: VirtualBluetoothListening
        let screen: HomeCarTableScreen
        let links = Box<[QuietLink]>([])
        private var tasks: [Task<Void, Never>] = []

        init(phoneAt: [LocalAddress]) {
            let (clock, wall, notes, links) = (self.clock, self.wall, self.notes, self.links)
            let store = InMemoryKeyValueStore()
            let wagon = HomeCarTableWhileListeningTests.wagon
            let camper = HomeCarTableWhileListeningTests.camper
            RememberedCars(store: store).used(wagon, at: Date(timeIntervalSince1970: 1_799_000_000))
            RememberedCars(store: store).used(camper, at: Date(timeIntervalSince1970: 1_799_900_000))
            ReceiverMemory(store: store).remember(camper)
            store.set(
                try? JSONEncoder().encode(VirtualCarIdentity.wagon.marks),
                forKey: BluetoothCarConnector.marksKeyPrefix + ReceiverInterfaceSize.key(for: wagon))
            addresses = VirtualLocalAddresses(phoneAt)
            let runtime = RuntimeEnv(
                clock: clock, random: DeterministicRandom(), fabric: InMemoryFabric(clock: clock),
                serviceBrowser: directory, notes: notes)
            let sink = EasyConnReverseSink(
                handshakeTimeoutNanos: 1_000_000 * 1_000_000_000, audioCushion: nil, inviteStepTimeout: nil)
            var environment = CastEnvironment(
                runtime: runtime, sinks: [sink],
                sources: [SourceOption(id: SourceID("synthetic.idle")) { IdleSource() }], store: store,
                localAddresses: addresses)
            environment.carListProtocols = [sink.id]
            environment.wallClock = { wall.now }
            // 以下几句照 App 入口的接法。
            let late = Box<BluetoothCarConnector?>(nil)
            let secret = Box<Data?>(nil)
            let vault = CarWiFiVault(
                storage: CarWiFiSecretStorage(
                    read: { secret.now }, write: { data in secret.change { $0 = data } },
                    delete: { secret.change { $0 = nil } }),
                notes: notes)
            environment.allowsBluetoothCast = true
            environment.carWiFi = vault
            environment.autoConnectBlocker = CarWiFiForCast.autoConnectBlocker(
                vault: vault, override: nil, castsOverWiFi: { CastPresentation.castsOverWiFi($0) },
                probesOnCarNetwork: true)
            environment.hotspotFlow = CarWiFiForCast.hotspotFlow(
                vault: vault, override: nil, castsOverWiFi: { CastPresentation.castsOverWiFi($0) },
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
            let connector = BluetoothCarConnector(
                makeScript: { _ in
                    BluetoothProbeScript(
                        steps: [.init(name: "ask", chunks: { _ in [Data([0x01])] })],
                        makeReader: { NoReplies() })
                },
                openLink: { _, events in
                    let link = QuietLink()
                    link.reports(to: events)
                    links.change { $0.append(link) }
                    return .init(link: link, start: {})
                },
                cast: { name, network in
                    await controller.castToCarHeardOverBluetooth(
                        named: name ?? "车机",
                        wifi: CarWiFiCredentials(networkName: network.name, password: network.password),
                        via: sink.id)
                },
                stopCast: { await controller.stopCasting() },
                notes: notes, clock: clock, marksStore: store)
            self.connector = connector
            late.change { $0 = connector }
            let listening = VirtualBluetoothListening(air: air, clock: clock, connector: connector)
            self.listening = listening
            screen = HomeCarTableScreen(controller.snapshots, receiverProtocol: sink.id)
            screen.follow(connector)
            // 听的那一圈照 App 入口的接法：报来的照先后交给控制器；「在投」跟着快照走，连接器正连着车机问热点
            // 的时候也算。
            // App 入口看着快照的那两句：没在投、清单里有车机，「蓝牙听到车机」那一组收起来；有没有一次投屏说给
            // 听的那一圈。
            screen.whenASnapshotArrives { snapshot in
                if snapshot.session == nil, !snapshot.receivers.rows.isEmpty { connector.dismiss() }
                listening.castingChanged(to: snapshot.session != nil)
            }
            tasks = [
                Task { await listening.deliver { await controller.bluetoothListening($0) } },
                // 连接器每走一步照先后报给控制器，再说给听的那一圈它是不是正办着。
                Task {
                    for await state in connector.connections() {
                        await controller.bluetoothConnection(state)
                        listening.connectorIsWorking(state.isWorking)
                    }
                },
            ]
        }

        static let wagonID = ReceiverInterfaceSize.key(for: HomeCarTableWhileListeningTests.wagon)

        /// App 到了前台：控制器开始找，听的那一圈起头。
        func open() async {
            await controller.startDiscovery()
            listening.cameToFront()
        }

        /// 切到后台：控制器、连接器、听的那一圈各说一声（App 入口就是这样叫的）。
        func leaveFront() async {
            listening.leftFront()
            connector.leftForeground()
            await controller.applicationDidEnterBackground()
        }

        /// 回到前台。
        func comeBack() async {
            await controller.applicationWillEnterForeground()
            connector.cameToForeground()
            listening.cameToFront()
        }

        /// 时间过去这么多秒（两只钟一起走）。拨之前、拨之后都等听的那一圈报来的被办完。
        func pass(seconds: Int, file: StaticString = #filePath, line: UInt = #line) async throws {
            let listening = self.listening
            try await waitUntil("听的那一圈报来的都办完了", file: file, line: line) { listening.isCaughtUp }
            wall.change { $0.addTimeInterval(Double(seconds)) }
            clock.advance(by: .seconds(Int64(seconds)))
            try await waitUntil("钟拨过之后报来的都办完了", file: file, line: line) { listening.isCaughtUp }
        }

        /// 连接器此刻往外说的那两样（订上的那一下先给一次现在的）。
        private func connectorSays() async -> (BluetoothCarConnection?, BluetoothAvailability?) {
            var connection: BluetoothCarConnection?
            for await now in connector.connections() {
                connection = now
                break
            }
            var availability: BluetoothAvailability?
            for await now in connector.availabilities() {
                availability = now
                break
            }
            return (connection, availability)
        }

        /// 界面追上了之后画的那一张：它最近画的那一张是照控制器此刻的清单、两路的说法、投屏的情形，和连接器
        /// 此刻说的那两样画的。
        func table(file: StaticString = #filePath, line: UInt = #line) async throws -> [String] {
            do {
                try await waitUntil("界面追上了", file: file, line: line) { [self] in await behind().isEmpty }
            } catch {
                XCTFail("界面没追上的是：\(await behind())", file: file, line: line)
                throw error
            }
            return screen.table
        }

        /// 界面最近画的那一张还落后在哪几样上（都追上了是空的）。
        private func behind() async -> [String] {
            guard listening.isCaughtUp else { return ["听的那一圈报来的还没办完"] }
            guard let drawn = screen.drawnFrom else { return ["一份快照都还没到"] }
            let asked = await controller.snapshot
            let (connection, availability) = await connectorSays()
            var behind: [String] = []
            if drawn.cars != asked.cars { behind.append("清单：\(drawn.cars) ≠ \(asked.cars)") }
            if drawn.carSearch != asked.carSearch {
                behind.append("两路的说法：\(drawn.carSearch) ≠ \(asked.carSearch)")
            }
            if drawn.session != asked.session { behind.append("投屏的情形") }
            if drawn.lastEnding != asked.lastEnding { behind.append("上一次怎么收的") }
            if drawn.autoRetry != asked.autoRetry { behind.append("自己接着办的那一段") }
            if screen.drawnConnection != connection {
                let drew = String(describing: screen.drawnConnection)
                behind.append("连接器说的：\(drew) ≠ \(String(describing: connection))")
            }
            if screen.drawnAvailability != availability { behind.append("蓝牙能不能用") }
            return behind
        }

        /// 控制器自己经蓝牙向车机要过几回。
        var automaticAsks: Int {
            notes.notes(about: "cast.auto.ask").filter { $0["state"] == "started" }.count
        }

        func close() async {
            await controller.applicationDidEnterBackground()
            tasks.forEach { $0.cancel() }
            screen.close()
        }
    }

    /// 宽屏车机的「自动连接」关着（看得成表）。从打开 App 起：两路都找过了才说「未发现」；车机开始广播，它那
    /// 一行亮起来、挪到上面；隔一段没听到不闪；不再广播，连着两段没听到才落回去；蓝牙关了说出来，开回来从头数。
    func testTheTableFollowsWhatIsHeardPartByPart() async throws {
        let stage = Stage(phoneAt: [Self.atHome])
        await stage.controller.setCarAutoConnect(false, for: Stage.wagonID)
        await stage.open()
        let wagon = VirtualCarIdentity.wagon

        // 刚打开（听的那一圈从这一下起一段 15 秒）：上次用的在前，哪一台都还不说「未发现」。
        var table = try await stage.table()
        XCTAssertEqual(table, Self.nothingYet)
        // 第 8 秒，网络那一路找满了，蓝牙头一段还没听满：照旧不说。
        try await stage.pass(seconds: 8)
        table = try await stage.table()
        XCTAssertEqual(table, Self.nothingYet)
        // 第 15 秒，蓝牙听满一段、一台都没听到：两台都是「未发现」，怎么办只在最后一行下面说一遍。
        try await stage.pass(seconds: 7)
        table = try await stage.table()
        XCTAssertEqual(table, Self.neitherFound)

        // 第 20 秒，宽屏车机开始广播：当场认出来，它那一行亮起来、挪到上面；另一台照旧「未发现」。
        try await stage.pass(seconds: 5)
        stage.air.advertise(wagon.heard)
        table = try await stage.table()
        XCTAssertEqual(table, Self.wagonHeard)
        try await stage.pass(seconds: 10)
        table = try await stage.table()
        XCTAssertEqual(table, Self.wagonHeard)

        // 第 31 秒起它有一整段（第 45–60 秒）没广播：一段没听到，那一行不动。
        try await stage.pass(seconds: 1)
        stage.air.silence(device: wagon.bluetoothDevice)
        try await stage.pass(seconds: 29)
        table = try await stage.table()
        XCTAssertEqual(table, Self.wagonHeard, "隔了一整段没听到：不闪")
        try await stage.pass(seconds: 2)
        stage.air.advertise(wagon.heard)
        table = try await stage.table()
        XCTAssertEqual(table, Self.wagonHeard)

        // 第 76 秒起它不再广播。第 90–105 秒那一段没听到：还在；第 105–120 秒那一段又没听到：落回去。
        try await stage.pass(seconds: 14)
        stage.air.silence(device: wagon.bluetoothDevice)
        try await stage.pass(seconds: 29)
        table = try await stage.table()
        XCTAssertEqual(table, Self.wagonHeard, "一段没听到：还算发现着")
        try await stage.pass(seconds: 15)
        table = try await stage.table()
        XCTAssertEqual(table, Self.neitherFound, "连着两段没听到：落回去，回到原来的先后")

        // 手机的蓝牙关了：上次用的那一台那一句说出来；别的行不带，下面不添怎么办的那一句。
        try await stage.pass(seconds: 1)
        stage.air.bluetoothIs(.off)
        table = try await stage.table()
        XCTAssertEqual(
            table,
            [
                "旅行车｜上次连接 · 蓝牙已关闭｜灰｜无图标｜开始投屏｜",
                "宽屏车机｜未发现｜灰｜无图标｜开始投屏｜",
            ])
        // 蓝牙开回来，人回到 App：从头数，没听满一段之前不说「未发现」；听满了才说。
        try await stage.pass(seconds: 9)
        stage.air.bluetoothIs(.usable)
        stage.listening.cameToFront()
        table = try await stage.table()
        XCTAssertEqual(table, Self.nothingYet)
        try await stage.pass(seconds: Self.part)
        table = try await stage.table()
        XCTAssertEqual(table, Self.neitherFound)

        XCTAssertEqual(stage.automaticAsks, 0, "「自动连接」关着：听到了也不自己去要")
        XCTAssertEqual(stage.links.now.count, 0, "从头到尾没碰车机的蓝牙")
        await stage.close()
    }

    /// 宽屏车机一直在广播（它的「自动连接」关着）。打开 App 它那一行当场亮；切到后台不听；回来当场又亮。之后
    /// 开着两个小时：表不变，界面收到的快照不跟着一段一段涨，钟上不攒闹钟。
    func testLeavingAndComingBackAndTwoHoursOpen() async throws {
        let stage = Stage(phoneAt: [Self.atHome])
        await stage.controller.setCarAutoConnect(false, for: Stage.wagonID)
        stage.air.advertise(VirtualCarIdentity.wagon.heard)
        await stage.open()

        // 刚打开：听到的那一台当场亮，另一台还不到说「未发现」的时候。这一刻两行谁在上不钉：「听到了」这件事
        // 连接器和控制器各报各的，哪一句先到界面不一定，先后跟着它变；网络那一路找满之后才定下来。
        let justHeard: Set = [
            "旅行车｜上次连接｜灰｜无图标｜开始投屏｜",
            "宽屏车机｜蓝牙已发现｜绿点｜蓝牙｜开始投屏｜",
        ]
        var table = try await stage.table()
        XCTAssertEqual(Set(table), justHeard)
        try await stage.pass(seconds: Self.part)
        table = try await stage.table()
        XCTAssertEqual(table, Self.wagonHeard)

        // 切到后台五分钟：不听（屏在后台没人看，表这里不看）。
        await stage.leaveFront()
        let partsBeforeLeaving = stage.listening.partsBegun
        try await stage.pass(seconds: 300)
        XCTAssertFalse(stage.listening.isListening)
        XCTAssertEqual(stage.listening.partsBegun, partsBeforeLeaving, "在后台：一段都没起")

        // 回到前台：当场又听到它、亮起来；找满了，另一台才又是「未发现」。
        await stage.comeBack()
        table = try await stage.table()
        XCTAssertEqual(Set(table), justHeard)
        try await stage.pass(seconds: Self.part)
        table = try await stage.table()
        XCTAssertEqual(table, Self.wagonHeard)

        // 就这样开着两个小时（480 段）。
        let before = (
            snapshots: stage.screen.snapshotsReceived, timers: stage.clock.pendingDelays.count,
            parts: stage.listening.partsBegun
        )
        for _ in 0..<480 { try await stage.pass(seconds: Self.part) }
        table = try await stage.table()
        XCTAssertEqual(table, Self.wagonHeard)
        XCTAssertEqual(stage.listening.partsBegun - before.parts, 480, "一段接一段，没停过")
        XCTAssertLessThanOrEqual(
            stage.screen.snapshotsReceived - before.snapshots, 2, "清单没变就不发快照：不跟着每一段涨")
        XCTAssertEqual(stage.clock.pendingDelays.count, before.timers, "钟上挂着的闹钟没有越攒越多")
        XCTAssertEqual(stage.automaticAsks, 0)
        await stage.close()
    }

    /// 宽屏车机的「自动连接」开着：蓝牙里听到它，App 不等人点，自己去向它要热点——那一段屏上，它那一行说在
    /// 连、在取热点，按钮是停止，蓝牙图标点亮；另一台的按钮灰着。点了停止：它那一行回到「蓝牙已发现」，之后
    /// 再听到它不再自己去要（点了停止的十分钟里）。
    func testTheTableWhileTheAppAsksTheCarItHeardByItself() async throws {
        let stage = Stage(phoneAt: [Self.atHome])
        await stage.open()
        var table = try await stage.table()
        XCTAssertEqual(table, Self.nothingYet)

        // 第 3 秒它开始广播：认得出、开关开着——App 自己去连它的蓝牙。
        try await stage.pass(seconds: 3)
        stage.air.advertise(VirtualCarIdentity.wagon.heard)
        try await waitUntil("听到了认得出的车机：自己去要") { stage.links.now.count == 1 }
        XCTAssertEqual(stage.automaticAsks, 1)
        // 那一段的样子。两行谁在上、它那一行图示亮不亮这里不钉。
        func asking(_ sentence: String) -> Set<String> {
            ["旅行车｜上次连接｜无图标｜开始投屏（灰）｜", "宽屏车机｜\(sentence)｜蓝牙亮｜停止投屏｜"]
        }
        table = try await stage.table()
        XCTAssertEqual(Set(table.map(Self.withoutTheDot)), asking("正在通过蓝牙连接车机"))
        stage.links.now.last?.send(.connecting)
        stage.links.now.last?.send(.connected)
        stage.links.now.last?.send(.opened(maximumChunk: 20))
        table = try await stage.table()
        XCTAssertEqual(Set(table.map(Self.withoutTheDot)), asking("正在获取车机热点"))

        // 点了停止：蓝牙那一头收了，接着听；它还在广播，又听到了：那一行是「蓝牙已发现」，两台的按钮都点得了。
        // （收了、还没重新听到它的那一小会儿这里不看。）
        await stage.controller.stopCasting()
        try await waitUntil("蓝牙那一头收了，又听上了") { stage.listening.isListening }
        table = try await stage.table()
        XCTAssertEqual(
            Set(table),
            [
                "旅行车｜上次连接｜灰｜无图标｜开始投屏｜",
                "宽屏车机｜蓝牙已发现｜绿点｜蓝牙｜开始投屏｜",
            ])
        // 又听了两段，每段都听到它：不再自己去要。
        try await stage.pass(seconds: Self.part)
        try await stage.pass(seconds: Self.part)
        table = try await stage.table()
        XCTAssertEqual(table, Self.wagonHeard)
        XCTAssertEqual(stage.automaticAsks, 1, "点了停止的十分钟里：听到了也不自己去要")
        XCTAssertEqual(stage.links.now.count, 1)
        await stage.close()
    }
}
