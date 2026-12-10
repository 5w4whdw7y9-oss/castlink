import CastLinkCore
import CastLinkPorts
import CastLinkPresentation
import Foundation
import Simulation
import XCTest

@testable import CastLinkAppCore

/// 「添加车机」从头串到尾：展示层把表单里填的交给真的控制器（带着手填的热点去连的那条路）→ 展示层照快照画
/// 出来的首页。
///
/// 这一次投屏起头时还没有哪一台车机是它的主：清单里先占着暂定的那一行。这里看那一行每一步在屏上的样子，旁边
/// 记着的车机、「添加车机」那一行各是什么样；填的热点名称和密码不出现在快照和记录里。车名、热点、地址都是编的。
/// 这里的车机始终没露面（找到车机、投上、热点记到它名下那一半在控制器自己的用例里）。
final class AddCarThroughControllerTests: XCTestCase {
    private static let easyConn = SinkID("easyconn.reverse")
    private static let car = DiscoveredPeer(
        id: "192.168.43.2:10930", name: "我的车", sinkID: easyConn, identity: "HU-0001")
    private static let atHome = LocalAddress(
        interfaceName: "en0", address: "192.168.1.50", prefixLength: 24)
    private static let typed = WiFiForm(networkName: "Car-AP-TEST", password: "car-pass-test")

    /// 一部手机，人在家（不在哪一台车机的网络上）。`usedBefore`：之前投成过一台（「我的车」，上次用的那一台）。
    private struct Phone {
        let clock = VirtualClock()
        let notes = RecordingNotes()
        let wifi = InMemoryCarWiFiStore()
        let controller: CastController
        let presentation = CastPresentation(copy: .chineseSimplified)

        init(usedBefore: Bool) {
            let store = InMemoryKeyValueStore()
            if usedBefore {
                let car = AddCarThroughControllerTests.car
                RememberedCars(store: store).used(car, at: Date(timeIntervalSince1970: 1_799_000_000))
                ReceiverMemory(store: store).remember(car)
            }
            let source = PassiveSource()
            let sink = QuietSink(id: AddCarThroughControllerTests.easyConn)
            var environment = CastEnvironment(
                runtime: RuntimeEnv(
                    clock: clock, random: DeterministicRandom(), fabric: InMemoryFabric(), notes: notes),
                sinks: [sink], sources: [SourceOption(id: source.id) { _ in source }], store: store,
                localAddresses: StaticAddresses([AddCarThroughControllerTests.atHome]))
            environment.carListProtocols = [sink.id]
            environment.wallClock = { Date(timeIntervalSince1970: 1_800_000_000) }
            environment.carWiFi = wifi
            environment.allowsBluetoothCast = true
            environment.hotspotFlow = HotspotFlow(
                applies: { _ in true }, hasSavedHotspot: { _ in false }, askCar: nil,
                savedHotspot: { _ in nil }, carIsHeard: { false })
            controller = CastController(environment)
        }

        /// 表单里的「开始投屏」：填的那一组经展示层交给控制器（界面就是这样接的）。
        func addCar(_ form: WiFiForm) async -> BluetoothCarCastAnswer {
            let request = presentation.newCarRequest(form)
            return await controller.castToANewCar(named: request.name, joining: request.wifi)
        }

        /// 首页此刻画出来的：那张表一组一行（名字｜那一句｜按钮），和「添加车机」那一行。
        func home() async -> (table: [String], addCar: AddCarRow?) {
            let snapshot = await controller.snapshot
            let connection: BluetoothCarConnection? = .some(.notHeard(stillListening: true))
            let order = CastPresentation.carTableOrder(
                CarTableOrder(), for: snapshot, connection: connection, bluetooth: .usable)
            let home = presentation.castHome(
                snapshot, receiverProtocol: AddCarThroughControllerTests.easyConn, savedWiFi: [:],
                now: Date(timeIntervalSince1970: 1_800_000_000))
            let cars = presentation.carsAtHome(
                connection, home: home, snapshot: snapshot, bluetooth: .usable, savedWiFi: [:],
                addsCars: true, order: order)
            return ((cars.table ?? []).map(Self.line), cars.addCar)
        }

        /// 等车机露面的那一段到点、收场为「未找到车机」。`mark`：点之前钟上挂过几只闹钟。
        func theCarNeverShowsUp(since mark: Int, file: StaticString = #filePath, line: UInt = #line)
            async throws
        {
            let armed = await clock.newTimer(since: mark, lasting: .seconds(20))
            XCTAssertTrue(armed, "前提：挂上了等车机露面的闹钟", file: file, line: line)
            clock.advance(by: .seconds(20))
            let controller = self.controller
            try await waitUntil("收场为未找到车机", file: file, line: line) {
                await controller.snapshot.lastFailure?.reason == .carNotFound
            }
        }

        /// 这几串字在快照和记录里出现的地方（一处都没有是空的）。
        func whereItShows(_ texts: [String]) async -> [String] {
            let snapshot = String(reflecting: await controller.snapshot)
            let noted = notes.notes.map { note in
                note.topic + " " + note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
            }
            return texts.flatMap { text in
                (snapshot.contains(text) ? ["快照"] : []) + noted.filter { $0.contains(text) }
            }
        }

        /// 填的热点名称、密码在快照和记录里出现的地方。
        func whereTheTypedHotspotShows(_ form: WiFiForm) async -> [String] {
            await whereItShows([form.networkName, form.password])
        }

        private static func line(_ group: CarTableGroup) -> String {
            switch group.body {
            case .row(let row):
                let button: String
                switch row.action {
                case .start: button = "开始投屏"
                case .stop: button = "停止投屏"
                case .retry: button = "重试"
                case .setWiFi, .stopWaiting, .chooseCertificate: button = "别的按钮"
                }
                return [row.title, row.subtitle, button + (row.canAct ? "" : "（灰）")].joined(separator: "｜")
            case .card(let card):
                let button: String
                switch card.action {
                case .start, .joinAndCast: button = "开始投屏"
                case .stop: button = "停止投屏"
                case .retry, .retryJoin: button = "重试"
                }
                return [card.title, card.subtitle, button + (card.canAct ? "" : "（灰）")].joined(
                    separator: "｜")
            }
        }
    }

    /// 一台都没用过：点了之后清单里多一行「车机」、正在连、给「停止投屏」，「添加车机」等着；车机始终没露面，那一行
    /// 写「未找到车机」、按钮是灰的，「添加车机」又点得了；什么都没存。填的名称和密码哪里都不出现。
    func testAddingTheFirstCarThatNeverShowsUp() async throws {
        let phone = Phone(usedBefore: false)
        await phone.controller.startDiscovery()
        let before = await phone.home()
        XCTAssertEqual(before.table, [], "清单空着")
        XCTAssertEqual(before.addCar, AddCarRow(title: "添加车机", canAct: true))

        let mark = phone.clock.scheduledCount
        let answer = await phone.addCar(Self.typed)
        XCTAssertEqual(answer, .taken)
        let joining = await phone.home()
        XCTAssertEqual(joining.table, ["车机｜正在连接｜停止投屏"])
        XCTAssertEqual(joining.addCar, AddCarRow(title: "添加车机", canAct: false))

        try await phone.theCarNeverShowsUp(since: mark)
        let notFound = await phone.home()
        XCTAssertEqual(notFound.table, ["车机｜未找到车机｜开始投屏（灰）"])
        XCTAssertEqual(notFound.addCar, AddCarRow(title: "添加车机", canAct: true))

        let snapshot = await phone.controller.snapshot
        XCTAssertEqual(snapshot.cars.map(\.remembered), [false], "没找到：它不进用过的车机")
        XCTAssertNil(snapshot.lastReceiver)
        let stored = await phone.wifi.summaries()
        XCTAssertEqual(stored.count, 0, "没找到：什么都不存")
        let shows = await phone.whereTheTypedHotspotShows(Self.typed)
        XCTAssertEqual(shows, [], "填的热点名称和密码不进快照、不进记录")
        let nameShows = await phone.whereItShows(["车机"])
        XCTAssertEqual(nameShows, ["快照"], "前提：这样查，那一行的名字在快照里是看得见的")
    }

    /// 旁边有一台用过的车机（上次用的那一台，不在跟前）：添加的那一次在走的时候它等着；没找到之后，没成的那一行
    /// 是添加的那一台自己的、按钮是灰的，上次用的那一台照没在办的画、「开始投屏」点得了——不把这一次算到它名下，
    /// 也不给点了什么都不做的「重试」。
    func testAddingACarBesideTheLastCarDoesNotBlameTheLastCar() async throws {
        let phone = Phone(usedBefore: true)
        await phone.controller.startDiscovery()
        let before = await phone.home()
        XCTAssertEqual(before.table, ["我的车｜上次连接｜开始投屏"])

        let mark = phone.clock.scheduledCount
        let answer = await phone.addCar(Self.typed)
        XCTAssertEqual(answer, .taken)
        let joining = await phone.home()
        XCTAssertEqual(joining.table, ["车机｜正在连接｜停止投屏", "我的车｜上次连接｜开始投屏（灰）"])
        XCTAssertEqual(joining.addCar, AddCarRow(title: "添加车机", canAct: false))

        try await phone.theCarNeverShowsUp(since: mark)
        let notFound = await phone.home()
        XCTAssertEqual(notFound.table, ["我的车｜上次连接｜开始投屏", "车机｜未找到车机｜开始投屏（灰）"])
        XCTAssertEqual(notFound.addCar, AddCarRow(title: "添加车机", canAct: true))
        let shows = await phone.whereTheTypedHotspotShows(Self.typed)
        XCTAssertEqual(shows, [], "填的热点名称和密码不进快照、不进记录")
    }
}

private final class QuietSink: ProjectionSink, @unchecked Sendable {
    let id: SinkID
    let capabilities = SinkCapabilities(
        codecs: [.h264], maxWidth: 1920, maxHeight: 720, maxFPS: 60, wantsAudio: true, sendsInput: true)

    init(id: SinkID) { self.id = id }

    func discover(env: RuntimeEnv) -> AsyncStream<DiscoveredPeer> { AsyncStream { _ in } }

    func connect(to peer: DiscoveredPeer, env: RuntimeEnv) async throws -> any SinkSession {
        throw TransportError.refused
    }
}

private final class PassiveSource: ProjectionSource, @unchecked Sendable {
    let id = SourceID("carplay.same-device")
    let capabilities = SourceCapabilities(
        codecs: [.h264], maxWidth: 1920, maxHeight: 1080, maxFPS: 60, providesAudio: true)
    var holdsSinkUntilWiFiReady: Bool { true }

    func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
        AsyncStream { _ in }
    }

    func inject(_ event: InputEvent) async {}
    func stop() async {}
}

private struct StaticAddresses: LocalAddressProvider {
    let list: [LocalAddress]
    init(_ list: [LocalAddress]) { self.list = list }
    func currentAddresses() -> [LocalAddress] { list }
}
