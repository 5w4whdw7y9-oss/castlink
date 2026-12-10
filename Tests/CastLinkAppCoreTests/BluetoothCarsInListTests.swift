import CastLinkCore
import CastLinkPorts
import Simulation
import XCTest

@testable import CastLinkAppCore

/// 蓝牙里听到的车机进首页那张清单：听的那一圈报来的几声（`CastController.bluetoothListening`），控制器照它记
/// 每台听到着没有、蓝牙这一路此刻说得了什么。这里直接报那几声；谁来报（App 入口里那一圈）不在这里。
final class BluetoothCarsInListTests: XCTestCase {
    private let one = BluetoothCarHeard(
        device: "sha256:0a1b2c3d", advertisement: "sha256:11223344", name: "试驾车")
    private let two = BluetoothCarHeard(device: "sha256:99887766", name: nil)

    private func makeController(in world: World = World()) -> CastController {
        var environment = CastEnvironment(
            runtime: world.runtime, sinks: [world.sink], sources: world.sources, store: world.store)
        environment.carListProtocols = [world.sink.id]
        return CastController(environment)
    }

    private func path(_ state: CarSearch.State, listened: Bool = false) -> CarSearch.Path {
        CarSearch.Path(state: state, hasCompletedAWindow: listened)
    }

    /// 没人报过之前这一路是「没接上」，清单里没有蓝牙的行。
    func testBeforeAnythingIsReportedThePathIsNotWired() async {
        let controller = makeController()
        let snapshot = await controller.snapshot
        XCTAssertEqual(snapshot.carSearch.bluetooth, path(.unavailable(.notWired)))
        XCTAssertEqual(snapshot.cars, [])
    }

    /// 听到的每一台各占一行：`ble|` 加设备摘要，算蓝牙里发现着，名下存不了东西，名字是广播里的（没带为空）。
    /// 这一路听满两段之前不说「找过了」；一台连着两个听满的段没再听到才拿掉。
    func testEachCarHeardTakesItsOwnRowAndLeavesAfterTwoWholePartsWithoutIt() async {
        let controller = makeController()
        await controller.bluetoothListening(.partBegan)
        await controller.bluetoothListening(.heard(one))
        await controller.bluetoothListening(.heard(two))
        await controller.bluetoothListening(.heard(one))
        var snapshot = await controller.snapshot
        XCTAssertEqual(snapshot.cars.map(\.id), ["ble|sha256:0a1b2c3d", "ble|sha256:99887766"])
        XCTAssertEqual(snapshot.cars.map(\.name), ["试驾车", ""])
        XCTAssertEqual(snapshot.cars.map(\.found), [.bluetooth, .bluetooth])
        XCTAssertEqual(snapshot.cars.map(\.remembered), [false, false])
        XCTAssertEqual(snapshot.cars.map(\.settingsKey), [nil, nil])
        XCTAssertEqual(snapshot.cars.map(\.receiver), [nil, nil])
        XCTAssertEqual(snapshot.carSearch.bluetooth, path(.searching), "一段还没听满")

        await controller.bluetoothListening(.partEnded(whole: true))
        await controller.bluetoothListening(.partBegan)
        await controller.bluetoothListening(.heard(one))
        snapshot = await controller.snapshot
        XCTAssertEqual(snapshot.carSearch.bluetooth, path(.searching), "只听满了一段")
        await controller.bluetoothListening(.partEnded(whole: true))
        snapshot = await controller.snapshot
        XCTAssertEqual(snapshot.carSearch.bluetooth, path(.searching, listened: true), "听满两段")
        XCTAssertEqual(snapshot.cars.count, 2, "另一台只有一段没听到：还在")

        await controller.bluetoothListening(.partBegan)
        await controller.bluetoothListening(.heard(one))
        await controller.bluetoothListening(.partEnded(whole: true))
        snapshot = await controller.snapshot
        XCTAssertEqual(snapshot.cars.map(\.id), ["ble|sha256:0a1b2c3d"], "连着两段没听到的拿掉了")
    }

    /// 被当场停掉的那一段不数「没听到」。我们自己不听的那一阵（在投）：听到过的留在清单里、不算发现着，这一路
    /// 说的是为什么没在听；每台「连着几段没听到」不随新的一轮清零，这一路「听满了几段」从头数。
    func testACutShortPartDoesNotCountAndACarsCountSurvivesANewRound() async {
        let controller = makeController()
        await controller.bluetoothListening(.partBegan)
        await controller.bluetoothListening(.heard(two))
        await controller.bluetoothListening(.partEnded(whole: true))
        await controller.bluetoothListening(.partBegan)
        await controller.bluetoothListening(.partEnded(whole: true))
        await controller.bluetoothListening(.partBegan)
        await controller.bluetoothListening(.partEnded(whole: false))
        var snapshot = await controller.snapshot
        XCTAssertEqual(snapshot.cars.map(\.id), ["ble|sha256:99887766"], "被停掉的那一段不算第二段")
        XCTAssertEqual(snapshot.cars.first?.found, .bluetooth)

        await controller.bluetoothListening(.stopped(.casting))
        snapshot = await controller.snapshot
        XCTAssertEqual(snapshot.cars.map(\.id), ["ble|sha256:99887766"], "我们自己不听：留在清单里")
        XCTAssertEqual(snapshot.cars.first?.found, [], "可不算发现着")
        XCTAssertEqual(snapshot.carSearch.bluetooth, path(.paused(.casting)))

        await controller.bluetoothListening(.partBegan)
        snapshot = await controller.snapshot
        XCTAssertEqual(snapshot.carSearch.bluetooth, path(.searching), "新的一轮从头数")
        XCTAssertEqual(snapshot.cars.first?.found, [], "重新听到之前不算发现着")
        await controller.bluetoothListening(.partEnded(whole: true))
        snapshot = await controller.snapshot
        XCTAssertEqual(snapshot.cars, [], "停之前已经有一段没听到，新的一轮又一段：拿掉")
    }

    /// 蓝牙用不了：这一路说是哪一种；听到过的留着、不算发现着；重新听上之后再听满两段才说得了「找过了」。
    func testWhenBluetoothCannotBeUsedThePathSaysWhich() async {
        let controller = makeController()
        await controller.bluetoothListening(.partBegan)
        await controller.bluetoothListening(.heard(one))
        await controller.bluetoothListening(.partEnded(whole: true))
        await controller.bluetoothListening(.partBegan)
        await controller.bluetoothListening(.heard(one))
        await controller.bluetoothListening(.partEnded(whole: true))
        let cases: [(BluetoothSurveyUnavailable, CarSearch.Unavailable)] = [
            (.poweredOff, .bluetoothOff), (.unauthorized, .bluetoothUnauthorized),
            (.unknown, .bluetoothUnauthorized), (.unsupported, .bluetoothUnsupported),
        ]
        for (reported, said) in cases {
            await controller.bluetoothListening(.unavailable(reported))
            let snapshot = await controller.snapshot
            XCTAssertEqual(snapshot.carSearch.bluetooth, path(.unavailable(said)), "\(reported)")
            XCTAssertEqual(snapshot.cars.map(\.found), [[]], "\(reported)")
        }
        await controller.bluetoothListening(.stopped(.notInFront))
        var snapshot = await controller.snapshot
        XCTAssertEqual(snapshot.carSearch.bluetooth, path(.paused(.notInFront)))

        await controller.bluetoothListening(.partBegan)
        await controller.bluetoothListening(.heard(one))
        await controller.bluetoothListening(.partEnded(whole: true))
        snapshot = await controller.snapshot
        XCTAssertEqual(snapshot.carSearch.bluetooth, path(.searching), "用不了的那一阵不算听过")
        XCTAssertEqual(snapshot.cars.map(\.found), [.bluetooth])
    }

    /// 选的投屏协议蓝牙帮不上：这一路说「这种协议用不着」，听到过的那几行不留。还没说「听上了」就报来的一台不认。
    func testAnotherProtocolDropsTheRowsAndACarReportedBeforeAPartBeganIsNotTaken() async {
        let controller = makeController()
        await controller.bluetoothListening(.heard(one))
        var snapshot = await controller.snapshot
        XCTAssertEqual(snapshot.cars, [], "还没说听上")
        await controller.bluetoothListening(.partBegan)
        await controller.bluetoothListening(.heard(one))
        await controller.bluetoothListening(.stopped(.otherProtocol))
        snapshot = await controller.snapshot
        XCTAssertEqual(snapshot.cars, [])
        XCTAssertEqual(snapshot.carSearch.bluetooth, path(.unavailable(.otherProtocol)))
    }

    /// 认车：蓝牙里听到的那一台，设备的摘要（或者广播那一串的摘要）和一台用过的车机名下记着的蓝牙记号对得上——
    /// 不另起一行，并进那台车机自己那一行（算蓝牙里发现着，记下它本来会占的那一行的标识）。对不上的照旧各占
    /// 一行。我们自己不听的时候那台车机不算发现着，认出来的这件事不变。
    func testACarHeardThatMatchesTheMarksKeptUnderARememberedCarJoinsItsRow() async throws {
        let world = World()
        let key = "\(world.sink.id.raw)|HU-0001"
        RememberedCars(store: world.store).used(
            DiscoveredPeer(id: "192.168.43.1:10930", name: "试驾车", sinkID: world.sink.id, identity: "HU-0001"),
            at: Date(timeIntervalSince1970: 1_800_000_000))
        world.store.set(
            try JSONEncoder().encode(
                BluetoothCarMarks(advertisement: "sha256:11223344", device: "sha256:0a1b2c3d")),
            forKey: BluetoothCarConnector.marksKeyPrefix + key)
        let controller = makeController(in: world)
        var snapshot = await controller.snapshot
        XCTAssertEqual(snapshot.cars.map(\.id), [key])
        XCTAssertEqual(snapshot.cars.first?.found, [], "还没听到")
        XCTAssertNil(snapshot.cars.first?.absorbed)

        await controller.bluetoothListening(.partBegan)
        await controller.bluetoothListening(.heard(one))
        snapshot = await controller.snapshot
        XCTAssertEqual(snapshot.cars.map(\.id), [key], "设备的摘要对得上：并进它那一行")
        XCTAssertEqual(snapshot.cars.first?.found, .bluetooth)
        XCTAssertEqual(snapshot.cars.first?.absorbed, "ble|sha256:0a1b2c3d")
        XCTAssertEqual(snapshot.cars.first?.remembered, true)
        XCTAssertEqual(snapshot.cars.first?.name, "试驾车", "名字还是记着的那一个")

        await controller.bluetoothListening(.heard(two))
        snapshot = await controller.snapshot
        XCTAssertEqual(snapshot.cars.map(\.id), ["ble|sha256:99887766", key], "对不上的各占一行")

        // 系统给设备的号换了、广播那一串没变：照广播那一串认。
        await controller.bluetoothListening(
            .heard(BluetoothCarHeard(device: "sha256:deadbeef", advertisement: "sha256:11223344", name: nil)))
        snapshot = await controller.snapshot
        XCTAssertEqual(snapshot.cars.map(\.id), ["ble|sha256:99887766", key])

        await controller.bluetoothListening(.stopped(.casting))
        snapshot = await controller.snapshot
        let car = snapshot.cars.first { $0.id == key }
        XCTAssertEqual(car?.found, [], "我们自己不听：不算发现着")
        XCTAssertNotNil(car?.absorbed, "认出来的这件事不变")
    }

    /// 同一台车机一段里报了又报、什么都没变：不另发快照（真手机上广播一秒里来好几次）。变了的才发。
    func testHearingTheSameCarAgainDoesNotPublishAnotherSnapshot() async throws {
        let controller = makeController()
        let counter = SnapshotCounter(controller.snapshots)
        defer { counter.cancel() }
        await controller.bluetoothListening(.partBegan)
        await controller.bluetoothListening(.heard(one))
        try await waitUntil("听到一台：清单变了，发了一份") {
            counter.latest?.cars.map(\.id) == ["ble|sha256:0a1b2c3d"]
        }
        let published = counter.count
        for _ in 0..<20 { await controller.bluetoothListening(.heard(one)) }
        for _ in 0..<200 { await Task.yield() }
        XCTAssertEqual(counter.count, published, "同一台又报了 20 次：没有新的一份")
        await controller.bluetoothListening(.heard(two))
        try await waitUntil("又听到一台：发了") { counter.latest?.cars.count == 2 }
    }

    /// 界面订着的那条快照流：到过几份、最近一份。
    private final class SnapshotCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var seen = 0
        private var last: CastSnapshot?
        private var task: Task<Void, Never>?

        init(_ snapshots: AsyncStream<CastSnapshot>) {
            task = Task { [weak self] in
                for await snapshot in snapshots {
                    self?.lock.withLock {
                        self?.seen += 1
                        self?.last = snapshot
                    }
                }
            }
        }

        var count: Int { lock.withLock { seen } }
        var latest: CastSnapshot? { lock.withLock { last } }
        func cancel() { task?.cancel() }
    }
}
