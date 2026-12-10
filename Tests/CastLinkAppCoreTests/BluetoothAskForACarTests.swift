import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CastLinkAppCore

/// 控制器经蓝牙向一台车机要热点的那一回，从头到尾算在那一台名下：
///
/// - 蓝牙那几步（在找、在连、在要……）和没成的原因挂在清单里它那一行（连接器的状态由组合根照先后报来，
///   `CastController.bluetoothConnection`），界面不用自己记「用户点的是哪一台」。
/// - 要来的热点带回来开投时，这一次投屏也算在它名下——点的是乙，就不落到上次用的甲那一行。
/// - 界面自己叫连接器的那一回（蓝牙里听到、认不出是哪一台的那一组）控制器不知道是替谁：哪一行都不挂。
final class BluetoothAskForACarTests: XCTestCase {
    private static let hotspot = CarWiFiCredentials(networkName: "Car-AP", password: "car-pass-12")

    private final class Asks: @unchecked Sendable {
        private let lock = NSLock()
        private var said: [String] = []
        var all: [String] { lock.withLock { said } }
        func add(_ what: String) { lock.withLock { said.append(what) } }
    }

    private struct Rig {
        let world = World()
        let asks = Asks()
        let controller: CastController
        let (first, second): (String, String)

        /// 两台用过的车机都不在网络上：甲是上次用的，乙更早用过；乙名下记着蓝牙记号，甲没有（`firstHasMarks`
        /// 给了才有）。名下都没存着热点。
        init(firstHasMarks: Bool = false) throws {
            let sink = world.sink.id
            let one = DiscoveredPeer(id: "192.168.43.1:10930", name: "甲", sinkID: sink, identity: "HU-1")
            let two = DiscoveredPeer(id: "192.168.50.1:10930", name: "乙", sinkID: sink, identity: "HU-2")
            let cars = RememberedCars(store: world.store)
            cars.used(two, at: Date(timeIntervalSince1970: 1_800_000_000))
            cars.used(one, at: Date(timeIntervalSince1970: 1_800_000_600))
            ReceiverMemory(store: world.store).remember(one)
            (first, second) = (ReceiverInterfaceSize.key(for: one), ReceiverInterfaceSize.key(for: two))
            world.store.set(
                try JSONEncoder().encode(BluetoothCarMarks(device: "sha256:0a1b2c3d")),
                forKey: BluetoothCarConnector.marksKeyPrefix + second)
            if firstHasMarks {
                world.store.set(
                    try JSONEncoder().encode(BluetoothCarMarks(device: "sha256:aaaa0000")),
                    forKey: BluetoothCarConnector.marksKeyPrefix + first)
            }
            var environment = CastEnvironment(
                runtime: world.runtime, sinks: [world.sink], sources: world.sources, store: world.store)
            environment.allowsBluetoothCast = true
            environment.carListProtocols = [sink]
            environment.hotspotFlow = HotspotFlow(
                applies: { _ in true }, hasSavedHotspot: { _ in false },
                askCar: { [asks] in asks.add("asked") },
                stopAsking: { [asks] in asks.add("stop") },
                aim: { [asks] aim in
                    let others = aim?.notThese.compactMap(\.device) ?? []
                    let strictly = aim?.mayStandIn == false ? " strictly" : ""
                    asks.add("only \(aim?.only.device ?? "anyone") not \(others)\(strictly)")
                })
            controller = CastController(environment)
        }

        func activities() async -> [String: CarActivity] {
            var byCar: [String: CarActivity] = [:]
            for car in await controller.snapshot.cars { byCar[car.id] = car.activity }
            return byCar
        }
    }

    /// 点表里的乙（不是上次用的那一台）：先点名、再去要；蓝牙那几步挂在乙那一行，甲那一行不动。没成的原因也
    /// 挂在乙那一行，再点一次就收起来。要到了、带着热点回来开投：这一次投屏在乙那一行，清单里还是两行。
    func testTappingACarHangsTheBluetoothStepsItsFailureAndTheCastOnThatCar() async throws {
        let rig = try Rig()
        let (controller, first, second) = (rig.controller, rig.first, rig.second)
        let cars = await controller.snapshot.cars
        XCTAssertEqual(Set(cars.map(\.id)), [first, second])
        XCTAssertEqual(cars.first { $0.id == first }?.isLastUsed, true)

        await controller.cast(toCar: second)
        XCTAssertEqual(rig.asks.all, ["only sha256:0a1b2c3d not []", "asked"], "先说只连乙，再去要")
        // 起头之前就在路上的旧状态（听到了、没在办）不算这一回收了场。
        await controller.bluetoothConnection(.heard(name: "乙"))
        var now = await rig.activities()
        XCTAssertEqual(now, [first: .none, second: .none], "连接器还没报在办")
        await controller.bluetoothConnection(.working(.searching))
        now = await rig.activities()
        XCTAssertEqual(now, [first: .none, second: .bluetooth(.searching)])
        await controller.bluetoothConnection(.working(.asking))
        now = await rig.activities()
        XCTAssertEqual(now[second], .bluetooth(.asking))

        await controller.bluetoothConnection(.failed(.carNotReached))
        now = await rig.activities()
        XCTAssertEqual(now[second], .ended(CarEnding(cause: .bluetooth(.carNotReached))))
        XCTAssertEqual(now[first], CarActivity.none)

        // 再点一次乙：上一回没成的那一句收起来；这一回要到了。
        await controller.cast(toCar: second)
        now = await rig.activities()
        XCTAssertEqual(now[second], CarActivity.none, "新的一回起头了，连接器还没报在办")
        await controller.bluetoothConnection(.working(.reaching))
        await controller.bluetoothConnection(.working(.handing))
        now = await rig.activities()
        XCTAssertEqual(now[second], .bluetooth(.handing))
        let answer = await controller.castToCarHeardOverBluetooth(
            named: "车机", wifi: Self.hotspot, via: rig.world.sink.id)
        XCTAssertEqual(answer, .taken)
        await controller.bluetoothConnection(.none)
        let casting = await controller.snapshot
        XCTAssertEqual(Set(casting.cars.map(\.id)), [first, second], "不另起一行暂定的车机")
        // 走到哪一段看这一刻（在等手机连上车机的热点、已经算一次在走的投屏）；要看的是它在乙那一行、热点是蓝牙
        // 里刚要来的。
        switch casting.cars.first(where: { $0.id == second })?.activity {
        case .joiningHotspot(_, _, .fromBluetooth)?, .locating(.fromBluetooth)?,
            .session(.hotspotFromBluetooth)?:
            break
        default:
            XCTFail("这一次投屏该在乙那一行：\(casting.cars.map(\.activity))")
        }
        XCTAssertEqual(casting.cars.first { $0.id == first }?.activity, CarActivity.none, "不落到上次用的甲")
        await controller.stopCasting()
    }

    /// 点名连乙的时候，别的记着的车机的记号（甲的）一起交过去：点名的那一台没听到、要退到恰好听到的另一台时，
    /// 蓝牙那一头靠它知道「这一台是甲，不能连」。
    func testTheOtherRememberedCarsMarksGoAlongWithTheName() async throws {
        let rig = try Rig(firstHasMarks: true)
        await rig.controller.cast(toCar: rig.second)
        XCTAssertEqual(rig.asks.all, ["only sha256:0a1b2c3d not [\"sha256:aaaa0000\"]", "asked"])
        await rig.controller.stopCasting()
        await rig.controller.cast(toCar: rig.first)
        XCTAssertEqual(rig.asks.all.suffix(2), ["only sha256:aaaa0000 not [\"sha256:0a1b2c3d\"]", "asked"])
    }

    /// 替乙要着热点的时候把乙删了：那一回不算数，蓝牙那一头叫停（不然要到了照样回来开投一台刚删掉的车机）；
    /// 乙不是上次用的那一台也一样。
    func testDeletingTheCarBeingAskedCallsTheAskOff() async throws {
        let rig = try Rig()
        let (controller, first, second) = (rig.controller, rig.first, rig.second)
        await controller.cast(toCar: second)
        await controller.bluetoothConnection(.working(.asking))
        let deleted = await controller.deleteCar(receiverKey: second)
        XCTAssertTrue(deleted)
        XCTAssertEqual(rig.asks.all.last, "stop")
        let after = await controller.snapshot
        XCTAssertEqual(after.cars.map(\.id), [first])
        // 连接器晚一拍才停：这当口它报来的「在办」不再挂到谁名下。
        await controller.bluetoothConnection(.working(.asking))
        let now = await rig.activities()
        XCTAssertEqual(now, [first: .none])
    }

    /// 点的是甲（名下没记着蓝牙记号）：说的是「不点名」，照样挂在甲那一行。界面自己叫连接器的那一回（控制器
    /// 没起头）：哪一行都不挂，带着热点回来的那一次投屏照旧是暂定的那一台、另占一行。
    func testACarWithoutMarksIsAskedWithoutANameAndAnAskTheControllerDidNotBeginHangsNowhere() async throws {
        let rig = try Rig()
        let (controller, first, second) = (rig.controller, rig.first, rig.second)
        await controller.cast(toCar: first)
        XCTAssertEqual(rig.asks.all, ["only anyone not []", "asked"])
        await controller.bluetoothConnection(.working(.searching))
        var now = await rig.activities()
        XCTAssertEqual(now, [first: .bluetooth(.searching), second: .none])
        await controller.bluetoothConnection(.failed(.carNotHeard))
        now = await rig.activities()
        XCTAssertEqual(now[first], .ended(CarEnding(cause: .bluetooth(.carNotHeard))))

        // 用户点了停止（接手了）：那一句收起来。之后界面自己叫连接器要了一回。
        await controller.stopCasting()
        await controller.bluetoothConnection(.none)
        await controller.bluetoothConnection(.working(.searching))
        now = await rig.activities()
        XCTAssertEqual(now, [first: .none, second: .none], "不知道是替谁要的：哪一行都不挂")
        await controller.bluetoothConnection(.working(.handing))
        let answer = await controller.castToCarHeardOverBluetooth(
            named: "车机", wifi: Self.hotspot, via: rig.world.sink.id)
        XCTAssertEqual(answer, .taken)
        let casting = await controller.snapshot
        XCTAssertEqual(casting.cars.count, 3, "暂定的那一台另占一行")
        XCTAssertEqual(casting.cars.first { $0.id == first }?.activity, CarActivity.none)
        XCTAssertEqual(casting.cars.first { $0.id == second }?.activity, CarActivity.none)
        await controller.stopCasting()
    }
}
