import CastLinkCore
import CastLinkPorts
import CastLinkPresentation
import EasyConnSink
import Foundation
import Simulation
import XCTest

@testable import CastLinkAppCore

/// 投着一台车机时，从首页它那一行点进去的那一页（车机详情）说的是不是它自己：车机热点读的是它名下存着的那
/// 一份，「自动连接」「屏幕 DPI」都在，「删除此车机」摆着、灰着。
///
/// 拿真的控制器和真的宿对着仿真里的一台车机，把一趟投屏从头走到出画面；再照界面的取法（首页那一行点进去带的
/// 是哪个标识、详情页拿它取哪一台）问展示层那一页上各是什么。两趟：
///
/// - 全清之后头一趟：经蓝牙要到热点 → 手机连上 → 车机不在网络上报到、对它多半在的地址试连找到 → 它在握手里
///   报了自己的编号。清单里它那一行是试连到的、没有身份；控制器认出了它是哪一台（清单里那一项挂着这一行）。
/// - 手机本来就连着车机的热点、车机照常报到：点了直接投，没经蓝牙——App 从头到尾没拿到过热点。投着的时候
///   车机撤了宣告、清单里没有它那一行了，那一页说的还是它。
///
/// 车名、编号、热点、地址都是编的。
final class CarPageOfTheCarBeingCastTests: XCTestCase {
    private static let sinkID = SinkID("easyconn.reverse")
    private static let service = ServiceInstanceID(name: "EasyConn", type: ServiceType("_EasyConn._tcp"))
    private static let identity = VirtualCarIdentity.wagon
    private static let gateway = "192.168.43.1"
    private static let onItsNetwork = LocalAddress(
        interfaceName: "en0", address: "192.168.43.230", prefixLength: 24)
    private static let hotspot = CarWiFiCredentials(networkName: "Car-AP-TEST", password: "car-pass-test")
    private static let carKey = ReceiverInterfaceSize.key(
        sinkID: sinkID.raw, identity: identity.announcedHUID)

    private final class Box<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Value
        init(_ value: Value) { self.value = value }
        var now: Value { lock.withLock { value } }
        func change(_ work: (inout Value) -> Void) { lock.withLock { work(&value) } }
    }

    /// 车载界面那一种内容源的替身：画面由用例一帧一帧给，每一帧都是带着这一回协商尺寸的关键帧。
    private final class OnDemandSource: ProjectionSource, @unchecked Sendable {
        let id = SourceID("carplay.same-device")
        let capabilities = SourceCapabilities(
            codecs: [.h264], maxWidth: 3840, maxHeight: 2160, maxFPS: 60, providesAudio: false)
        private let state = Box<(frames: AsyncStream<MediaFrame>.Continuation?, format: NegotiatedFormat?)>(
            (nil, nil))
        private let count = Box(0)

        func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
            let (stream, continuation) = AsyncStream<MediaFrame>.makeStream()
            state.change { $0 = (continuation, prefer) }
            return stream
        }

        func emit() {
            let (frames, format) = state.now
            guard let frames, let format else { return }
            count.change { $0 += 1 }
            let number = count.now
            let keyframe = SyntheticH264.keyframe(
                displayWidth: format.width, displayHeight: format.height, payload: Data([UInt8(number % 251)])
            )
            frames.yield(
                .video(
                    VideoFrame(
                        codec: .h264, annexB: keyframe, ptsNanos: Int64(number) * 33_000_000, keyframe: true))
            )
        }

        func inject(_ event: InputEvent) async {}

        func stop() async {
            state.now.frames?.finish()
        }
    }

    /// 那一页上的几样，照界面摆的写成字。
    private struct Page: Equatable, CustomStringConvertible {
        /// 「车机热点」那一行右边写的；没有这一行为 nil。点不了的带「（灰）」。
        var hotspot: String?
        /// 那一行读写的是哪把键。
        var hotspotKey: String?
        /// 「屏幕 DPI」那一行右边写的；没有这一行为 nil。点不了的带「（灰）」。
        var dpi: String?
        /// 那一组下面的说明（扫描到的车机认不出身份的那一句）。
        var note: String?
        /// 「自动连接」开着没有；没有这一行为 nil。
        var autoConnect: Bool?
        /// 「删除此车机」：没有这个按钮为 nil；点得了是空串；灰着的是它下面那一句。
        var delete: String?

        var description: String {
            [
                "热点=\(hotspot ?? "没有这一行")", "键=\(hotspotKey ?? "-")", "DPI=\(dpi ?? "没有这一行")",
                "说明=\(note ?? "-")", "自动连接=\(autoConnect.map { $0 ? "开" : "关" } ?? "没有这一行")",
                "删除=\(delete.map { $0.isEmpty ? "点得了" : "灰：" + $0 } ?? "没有这个按钮")",
            ].joined(separator: "｜")
        }
    }

    /// 一部手机，对着一台车机。存的东西是空的（装上头一次打开全清过）。
    private final class Trip: @unchecked Sendable {
        let clock = VirtualClock()
        let directory = InMemoryServiceDirectory()
        let notes = RecordingNotes()
        let addresses = VirtualLocalAddresses([])
        let source = OnDemandSource()
        let monitor: LocalLinkMonitor
        let vault: CarWiFiVault
        let controller: CastController
        let presentation = CastPresentation(copy: .chineseSimplified)

        init() {
            let (clock, notes, addresses, source) = (self.clock, self.notes, self.addresses, self.source)
            let wire = InMemoryFabric(clock: clock)
            let monitor = LocalLinkMonitor(addresses: addresses, clock: clock, notes: notes)
            self.monitor = monitor
            // 车机网络那一半：邀请口在它自己热点的那个地址上听着，握手里报的编号是成套的那一份。
            VirtualEasyConnCar(
                inviteEndpoint: TransportEndpoint(host: CarPageOfTheCarBeingCastTests.gateway, port: 10930),
                width: 1280, height: 720, pullCount: 1_000_000, reconnectable: true,
                reportedHUID: CarPageOfTheCarBeingCastTests.identity.serial
            ).start(env: RuntimeEnv(clock: clock, random: DeterministicRandom(seed: 2), fabric: wire))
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
            var environment = CastEnvironment(
                runtime: runtime, sinks: [EasyConnReverseSink(inviteCooldown: nil)],
                sources: [SourceOption(id: source.id) { source }], store: InMemoryKeyValueStore(),
                localAddresses: addresses)
            environment.wallClock = { Date(timeIntervalSince1970: 1_800_000_000) }
            // 以下几句照 App 入口的接法（蓝牙那一头这里不接：要到热点之后它叫的就是控制器的那一句）。
            environment.carListProtocols = [CarPageOfTheCarBeingCastTests.sinkID]
            environment.allowsBluetoothCast = true
            environment.carWiFi = vault
            environment.autoConnectBlocker = CarWiFiForCast.autoConnectBlocker(
                vault: vault, override: nil, castsOverWiFi: { _ in true }, probesOnCarNetwork: true)
            environment.hotspotFlow = CarWiFiForCast.hotspotFlow(
                vault: vault, override: nil, castsOverWiFi: { _ in true }, askCar: nil)
            controller = CastController(environment)
        }

        var stages: [String?] { notes.notes(about: "ble.cast.stage").map { $0["stage"] } }

        /// 手机连上了车机的热点；车机在这张网上不报到，浏览等满了转去试连。
        func thePhoneJoinsAndTheSilentCarIsProbed(file: StaticString = #filePath, line: UInt = #line)
            async throws
        {
            let mark = clock.scheduledCount
            addresses.set([CarPageOfTheCarBeingCastTests.onItsNetwork])
            monitor.recheck()
            await controller.refreshLocalAddresses()
            try await waitUntil("手机连上了车机的网，在找车机", file: file, line: line) { [self] in
                stages.contains("wifi_joined")
            }
            let waiting = await clock.newTimer(since: mark, lasting: CastController.bluetoothProbeAfter)
            XCTAssertTrue(waiting, "浏览没报：挂着试连的那只闹钟", file: file, line: line)
            clock.advance(by: CastController.bluetoothProbeAfter)
        }

        /// 手机本来就连着车机的热点（系统记着那个网，自己连上的）。
        func thePhoneIsAlreadyOnTheCarsNetwork() async {
            addresses.set([CarPageOfTheCarBeingCastTests.onItsNetwork])
            monitor.recheck()
            await controller.refreshLocalAddresses()
        }

        /// 车机在这张网上照常报到。
        func theCarAnnouncesItself() {
            directory.publish(
                ServiceInstance(
                    id: CarPageOfTheCarBeingCastTests.service,
                    addresses: [CarPageOfTheCarBeingCastTests.gateway], port: 49850,
                    txt: CarPageOfTheCarBeingCastTests.identity.announcement()))
        }

        /// 车机撤了宣告（实车连上两三秒就撤，收场之后才回来）。
        func theCarWithdrawsItsAnnouncement() {
            directory.withdraw(CarPageOfTheCarBeingCastTests.service)
        }

        /// 等到出画面（内容源的画面由这里一帧一帧给）。
        func untilThePicture(_ what: String, file: StaticString = #filePath, line: UInt = #line)
            async throws
        {
            let (controller, source) = (self.controller, self.source)
            try await waitUntil(what, file: file, line: line) {
                source.emit()
                if case .streaming? = await controller.snapshot.session?.phase { return true }
                return false
            }
        }

        /// 首页那张车机表里这一台那一组点进去，带的是哪个标识（照 `HomeView` 的接法：一行带它自己的标识；一组
        /// 先看「进哪一次的详情」，没有再看「进哪一台车机的那一页」）。
        func whatTheHomeRowOpens(_ carID: String, file: StaticString = #filePath, line: UInt = #line)
            async throws -> (receiverID: String?, carKey: String?)
        {
            let snapshot = await controller.snapshot
            let saved = vault.summaries()
            let connection: BluetoothCarConnection? = BluetoothCarConnection.none
            let order = CastPresentation.carTableOrder(
                CarTableOrder(), for: snapshot, connection: connection, bluetooth: .usable)
            let home = presentation.castHome(
                snapshot, receiverProtocol: CarPageOfTheCarBeingCastTests.sinkID, savedWiFi: saved,
                now: Date(timeIntervalSince1970: 1_800_000_000))
            let cars = presentation.carsAtHome(
                connection, home: home, snapshot: snapshot, bluetooth: .usable, savedWiFi: saved,
                addsCars: true, order: order)
            let group = try XCTUnwrap(
                cars.table?.first { $0.id == carID }, "首页那张表里有这一台：\(cars.table?.map(\.id) ?? [])",
                file: file, line: line)
            switch group.body {
            case .row(let row): return (row.id, nil)
            case .card(let card): return (card.detailRowID, card.detailRowID == nil ? card.detailCarKey : nil)
            }
        }

        /// 那一页上的几样，照 `CastDetailView` 的取法问展示层。
        func page(_ opened: (receiverID: String?, carKey: String?)) async -> Page {
            let snapshot = await controller.snapshot
            let saved = vault.summaries()
            let car = opened.carKey.flatMap { presentation.carDetails(forKey: $0, in: snapshot) }
            let receiver =
                opened.receiverID.flatMap { id in snapshot.receivers.rows.first { $0.peer.id == id } }
                ?? car?.row
            let settingsCar = presentation.settingsCar(about: receiver, in: snapshot)
            let peer = settingsCar?.peer ?? snapshot.session?.peer ?? snapshot.failedPeer
            let wifi = peer.flatMap { presentation.receiverWiFi(of: $0, in: snapshot, savedWiFi: saved) }
            let dpi = presentation.screenDPI(about: settingsCar, in: snapshot)
            let management = presentation.carManagement(about: receiver, in: snapshot)
            return Page(
                hotspot: wifi.map { $0.value + ($0.isEditable ? "" : "（灰）") },
                hotspotKey: wifi?.receiverKey,
                dpi: dpi.map { $0.value + ($0.isEditable ? "" : "（灰）") },
                note: presentation.perCarSettingsNote(about: settingsCar, in: snapshot),
                autoConnect: management?.autoConnect,
                delete: management.map { $0.canDelete ? "" : ($0.deleteDisabledNote ?? "灰，没有说明") })
        }
    }

    /// 全清之后头一趟：经蓝牙要到热点 → 手机连上 → 车机不报到、试连找到 → 握手里报了编号。清单里它那一行是
    /// 试连到的、没有身份；热点存在它自己名下。从首页它那一行点进去：车机热点是存着的那一份、「自动连接」在、
    /// 屏幕 DPI 点得了、没有「扫描发现的车机…」那一句，「删除此车机」灰着带那一句；收场之后再点进去一样，删除
    /// 点得了。照清单里那一行（没有身份的）取的话，这一页上热点是灰的「未设置」、没有「自动连接」。
    func testACarFoundByProbingHasItsOwnPageWhileItIsCastAndAfter() async throws {
        let trip = Trip()
        defer { trip.monitor.stop() }
        let controller = trip.controller
        await controller.startDiscovery()
        // 蓝牙那一头要到了热点：它叫的就是这一句。
        let answer = await controller.castToCarHeardOverBluetooth(
            named: Self.identity.name, wifi: Self.hotspot, via: Self.sinkID)
        XCTAssertEqual(answer, .taken)
        try await trip.thePhoneJoinsAndTheSilentCarIsProbed()
        try await trip.untilThePicture("试连找到了车机，出画面了")
        try await waitUntil("车机给的热点存完了") { trip.notes.notes(about: "ble.cast.saved").count == 1 }

        let casting = await controller.snapshot
        XCTAssertEqual(casting.receivers.rows.map(\.peer.origin), [.probed], "前提：清单里那一行是试连到的")
        XCTAssertEqual(casting.receivers.rows.map(\.peer.identity), [nil], "前提：它没有身份")
        XCTAssertEqual(casting.session?.peer.identity, Self.identity.announcedHUID, "前提：握手里报了编号")
        XCTAssertEqual(trip.vault.summaries().keys.sorted(), [Self.carKey], "前提：热点存在它自己名下")
        let opened = try await trip.whatTheHomeRowOpens(Self.carKey)
        XCTAssertEqual(opened.receiverID, "\(Self.gateway):10930", "首页那一行带的是试连到的那个地址")
        XCTAssertNil(opened.carKey)
        let whileCasting = await trip.page(opened)
        XCTAssertEqual(
            whileCasting,
            Page(
                hotspot: "Car-AP-TEST", hotspotKey: Self.carKey, dpi: "自动（203，屏宽 160 毫米）", note: nil,
                autoConnect: true, delete: "正在连接或投屏时无法删除。"))

        await controller.stopCasting()
        let afterwards = await trip.page(try await trip.whatTheHomeRowOpens(Self.carKey))
        XCTAssertEqual(
            afterwards,
            Page(
                hotspot: "Car-AP-TEST", hotspotKey: Self.carKey, dpi: "自动（203，屏宽 160 毫米）", note: nil,
                autoConnect: true, delete: ""))
        await controller.applicationDidEnterBackground()
    }

    /// 手机本来就连着车机的热点、车机照常报到：点了直接投，没经蓝牙。App 从头到尾没拿到过热点——没有东西
    /// 可存。头一回投出画面之前它还不算用过的车机：那一行是「未设置」，没有「自动连接」「删除此车机」。投成
    /// 之后那一行照实说「未保存（手机自行连接）」（点得了，读写的是它自己那把键），「自动连接」在、删除灰着。
    /// 投着的时候车机撤了宣告、清单里没有它那一行了：那一页说的还是它，这几样一样不少。
    func testACarCastOnTheNetworkThePhoneWasAlreadyOnHasNoHotspotToShow() async throws {
        let trip = Trip()
        defer { trip.monitor.stop() }
        let controller = trip.controller
        await trip.thePhoneIsAlreadyOnTheCarsNetwork()
        await controller.startDiscovery()
        trip.theCarAnnouncesItself()
        try await waitUntil("车机在清单里") { await controller.snapshot.receivers.rows.count == 1 }
        let listed = await controller.snapshot
        XCTAssertEqual(listed.receivers.rows.map(\.peer.identity), [Self.identity.announcedHUID])
        let before = await trip.page(try await trip.whatTheHomeRowOpens(Self.carKey))
        XCTAssertEqual(
            before,
            Page(hotspot: "未设置", hotspotKey: Self.carKey, dpi: "自动", note: nil, autoConnect: nil, delete: nil)
        )

        await controller.cast(to: try XCTUnwrap(listed.receivers.rows.first))
        try await trip.untilThePicture("直接投上了")
        XCTAssertEqual(trip.vault.summaries().count, 0, "没经蓝牙：没有热点可存")
        XCTAssertEqual(trip.stages, [], "没走带着热点去连的那条路")
        let itsPage = Page(
            hotspot: "未保存（手机自行连接）", hotspotKey: Self.carKey, dpi: "自动（203，屏宽 160 毫米）", note: nil,
            autoConnect: true, delete: "正在连接或投屏时无法删除。")
        let whileCasting = await trip.page(try await trip.whatTheHomeRowOpens(Self.carKey))
        XCTAssertEqual(whileCasting, itsPage)

        trip.theCarWithdrawsItsAnnouncement()
        try await waitUntil("车机撤了宣告，清单里没有它那一行了") {
            await controller.snapshot.receivers.rows.isEmpty
        }
        let unlisted = try await trip.whatTheHomeRowOpens(Self.carKey)
        let whileUnlisted = await trip.page(unlisted)
        XCTAssertEqual(whileUnlisted, itsPage, "清单里没有它那一行了，那一页还是它的：\(unlisted)")

        await controller.stopCasting()
        let afterwards = await trip.page(try await trip.whatTheHomeRowOpens(Self.carKey))
        XCTAssertEqual(afterwards.delete, "", "收场之后删除点得了")
        XCTAssertEqual(afterwards.autoConnect, true)
        await controller.applicationDidEnterBackground()
    }
}
