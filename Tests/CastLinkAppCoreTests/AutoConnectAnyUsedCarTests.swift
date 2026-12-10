import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CastLinkAppCore

/// 第二台车机的那一条宣告。
private let otherCarServiceID = ServiceInstanceID(name: "EasyConn (2)", type: ServiceType("_EasyConn._tcp"))

/// 自动连接的对象是**任何一台用过的（投出过画面的）、「自动连接」开着的车机**，不只是上次用的那一台：
///
/// - 一台用过的车机露面了、没在投：自己连，哪怕上次用的是另一台；
/// - 几台都该连：上次用的那一台优先，再是最近投出过画面的（`CastController.autoConnectOrder`）；排在前面的
///   那一台此刻连不得（开关关着……）就连下一台；
/// - 没投出过画面的（只给它存过热点的、头一回见的）不自己连；开关关着的不自己连；
/// - 别的拦法不变（人工断开之后的十分钟……，各有各的用例）。
///
/// 钟是虚拟的，墙上的钟由用例拨；宿是真的，对着仿真里的两台车机和服务目录。
final class AutoConnectAnyUsedCarTests: XCTestCase {
    private struct Car: Sendable {
        let name: String
        let identity: String
        let address: String
        let service: ServiceInstanceID
    }

    /// 两台车机摆在同一个网段上（家里两台测试台那样）：好看「两台都在的时候挑哪一台」。
    private static let wagon = Car(
        name: "宽屏车机", identity: "HU-0001", address: "192.168.43.77", service: carServiceID)
    private static let camper = Car(
        name: "旅行车", identity: "HU-0002", address: "192.168.43.78", service: otherCarServiceID)
    private static let phone = LocalAddress(interfaceName: "en0", address: "192.168.43.20", prefixLength: 24)

    private struct Scene: Sendable {
        let world = World()
        let wall = TestWallClock()
        let controller: CastController

        init() {
            var environment = CastEnvironment(
                runtime: world.runtime, sinks: [world.sink], sources: world.sources, store: world.store,
                localAddresses: VirtualLocalAddresses([AutoConnectAnyUsedCarTests.phone]))
            environment.carListProtocols = [world.sink.id]
            let wall = self.wall
            environment.wallClock = { wall.now }
            controller = CastController(environment)
        }

        func key(of car: Car) -> String { "\(world.sink.id.raw)|\(car.identity)" }

        /// 每一次开投是谁起的（`user` / `auto`），照先后。
        var starts: [String?] { world.notes.notes(about: "cast.start").map { $0["by"] } }
        /// 没自动连的每一笔的原因。
        var skipped: [String?] { world.notes.notes(about: "cast.auto.skipped").map { $0["why"] } }

        func announce(_ car: Car) {
            world.directory.publish(
                ServiceInstance(
                    id: car.service, addresses: [car.address], port: 49850,
                    txt: ["ec_name": car.name, "port": "10930", "huid": car.identity]))
        }

        func withdraw(_ car: Car) { world.directory.withdraw(car.service) }

        func listed() async -> [String] {
            await controller.snapshot.receivers.rows.compactMap(\.peer.identity).sorted()
        }

        /// 没在投的时候时间过去这么久：两只钟一起走。
        func idle(minutes: Double) {
            wall.advance(minutes: minutes)
            world.clock.advance(by: .seconds(Int64(minutes * 60)))
        }

        /// 这台车机露面，用户点它、投出画面、点停止，它再从网络上撤掉；之后过半小时（人工断开的十分钟过了）。
        func useOnce(_ car: Car) async throws {
            let controller = self.controller
            announce(car)
            try await waitUntil("\(car.name)在清单里") { await listed().contains(car.identity) }
            let row = try unwrap(
                await controller.snapshot.receivers.rows.first { $0.peer.identity == car.identity })
            await controller.cast(to: row)
            try await waitUntil("\(car.name)出画面了") { isStreaming(await controller.snapshot) }
            await controller.stopCasting()
            withdraw(car)
            try await waitUntil("\(car.name)从网络上撤了") { await !listed().contains(car.identity) }
            idle(minutes: 30)
        }

        /// 两台车机都上电、都用过：先用的宽屏车机，后用的旅行车——旅行车是上次用的那一台。两台此刻都不在
        /// 网络上，人工断开的十分钟早过了。
        func bothCarsUsedTheCamperLast() async throws {
            world.startCar(at: AutoConnectAnyUsedCarTests.wagon.address)
            world.startCar(at: AutoConnectAnyUsedCarTests.camper.address)
            await controller.startDiscovery()
            try await useOnce(AutoConnectAnyUsedCarTests.wagon)
            try await useOnce(AutoConnectAnyUsedCarTests.camper)
            let last = await controller.snapshot.lastReceiver?.identity
            XCTAssertEqual(last, AutoConnectAnyUsedCarTests.camper.identity, "前提：上次用的是旅行车")
            XCTAssertEqual(starts, ["user", "user"])
        }

        func waitUntilCasting(_ car: Car, file: StaticString = #filePath, line: UInt = #line) async throws {
            let controller = self.controller
            try await waitUntil("自己连上了\(car.name)", file: file, line: line) {
                let snapshot = await controller.snapshot
                return isStreaming(snapshot) && snapshot.session?.peer.identity == car.identity
            }
        }

        /// 让出去好多轮：有不该来的东西的话，这会儿它就来了。
        func settle() async {
            for _ in 0..<300 { await Task.yield() }
        }
    }

    /// 挑的先后：上次用的那一台排最前，别的照最近投出画面的时刻；没投出过画面的、表里没有的不在里面。
    func testTheOrderPutsTheLastUsedCarFirstThenTheMostRecentlyUsed() {
        func car(_ identity: String, usedAt seconds: TimeInterval?) -> RememberedCar {
            RememberedCar(
                sinkID: "s", identity: identity, name: identity,
                lastUsedAt: seconds.map { Date(timeIntervalSince1970: $0) })
        }
        let table = [
            car("a", usedAt: 100), car("b", usedAt: 300), car("c", usedAt: 200), car("d", usedAt: nil),
        ]
        let all = ["s|a", "s|b", "s|c", "s|d", "s|unknown"]
        XCTAssertEqual(
            CastController.autoConnectOrder(of: all, lastUsed: "s|a", remembered: table),
            ["s|a", "s|b", "s|c"], "上次用的在前，别的近的在前；只存过热点的、表里没有的不算")
        XCTAssertEqual(
            CastController.autoConnectOrder(of: all, lastUsed: nil, remembered: table), ["s|b", "s|c", "s|a"])
        XCTAssertEqual(
            CastController.autoConnectOrder(of: ["s|c", "s|c", "s|a"], lastUsed: "s|b", remembered: table),
            ["s|c", "s|a"], "上次用的那一台不在够得着的里面：照时刻；重复的只算一回")
        XCTAssertEqual(
            CastController.autoConnectOrder(of: ["s|d"], lastUsed: "s|d", remembered: table), ["s|d"],
            "上次用的那一台总算数")
        let tied = [car("y", usedAt: 100), car("x", usedAt: 100)]
        XCTAssertEqual(
            CastController.autoConnectOrder(of: ["s|y", "s|x"], lastUsed: nil, remembered: tied),
            ["s|x", "s|y"], "时刻一样照键排")
    }

    /// 用过的两台里，露面的是**不是上次用的**那一台：自己连上。原先只连上次用的那一台，这一台只列出来。
    /// 投出画面之后上次用的换成它。
    func testAUsedCarThatIsNotTheLastUsedOneIsConnectedByItself() async throws {
        let scene = Scene()
        try await scene.bothCarsUsedTheCamperLast()
        scene.announce(Self.wagon)
        try await scene.waitUntilCasting(Self.wagon)
        XCTAssertEqual(scene.starts, ["user", "user", "auto"])
        let last = await scene.controller.snapshot.lastReceiver?.identity
        XCTAssertEqual(last, Self.wagon.identity, "出了画面：上次用的换成它")
        await scene.controller.stopCasting()
    }

    /// 两台都在清单里、都该连：连上次用的那一台——哪怕轮到看的那一下是另一台刚出现。
    ///
    /// 摆法：点了停止的十分钟里两台都在清单里（都不连）；满了十分钟，不是上次用的那一台下线又出现——这一下
    /// 放开，两台都该连，挑的是上次用的那一台。（两台先后报上来、头一台报上来时清单里只有它的，连的就是它：
    /// 那不是「挑」，不在这一条里。）
    func testWithBothUsedCarsListedTheLastUsedOneIsChosen() async throws {
        let scene = Scene()
        try await scene.bothCarsUsedTheCamperLast()
        scene.announce(Self.camper)
        try await scene.waitUntilCasting(Self.camper)
        await scene.controller.stopCasting()
        scene.announce(Self.wagon)
        try await waitUntil("两台都在清单里") {
            await scene.listed() == [Self.wagon.identity, Self.camper.identity]
        }
        await scene.settle()
        XCTAssertEqual(scene.starts, ["user", "user", "auto"], "点了停止的十分钟里：哪一台都不自己连")
        XCTAssertEqual(scene.skipped, ["stopped"])

        scene.idle(minutes: 11)
        scene.withdraw(Self.wagon)
        try await waitUntil("宽屏车机下线了") { await scene.listed() == [Self.camper.identity] }
        scene.announce(Self.wagon)
        try await scene.waitUntilCasting(Self.camper)
        XCTAssertEqual(scene.starts, ["user", "user", "auto", "auto"])
        await scene.controller.stopCasting()
    }

    /// 上次用的那一台「自动连接」关着：连另一台用过的。两台的开关都关着：都只列出来，记一笔为什么。
    func testACarWhoseSwitchIsOffIsPassedOverForTheNextUsedCar() async throws {
        let scene = Scene()
        try await scene.bothCarsUsedTheCamperLast()
        await scene.controller.setCarAutoConnect(false, for: scene.key(of: Self.camper))
        scene.announce(Self.camper)
        try await waitUntil("旅行车在清单里") { await scene.listed() == [Self.camper.identity] }
        await scene.settle()
        XCTAssertEqual(scene.starts, ["user", "user"], "开关关着：只列出来")
        XCTAssertEqual(scene.skipped, ["disabled"])

        scene.announce(Self.wagon)
        try await scene.waitUntilCasting(Self.wagon)
        XCTAssertEqual(scene.starts, ["user", "user", "auto"], "上次用的那一台关着：连另一台用过的")
        await scene.controller.stopCasting()
    }

    /// 没投出过画面的不自己连：头一回见的车机；只给它存过热点、记进了用过的车机表的那一种。
    func testACarThatNeverGotAPictureIsNotConnectedByItself() async throws {
        let scene = Scene()
        scene.world.startCar(at: Self.camper.address)
        await scene.controller.startDiscovery()
        scene.announce(Self.camper)
        try await waitUntil("旅行车在清单里") { await scene.listed() == [Self.camper.identity] }
        await scene.settle()
        XCTAssertEqual(scene.starts, [], "头一回见的车机：不自己连")

        // 给它存了热点：记进了用过的车机表，可还没投出过画面。
        let key = scene.key(of: Self.camper)
        await scene.controller.carWiFiSaved(for: key)
        let adopted = await scene.controller.snapshot.cars.first { $0.id == key }
        XCTAssertEqual(adopted?.remembered, true, "前提：记进了用过的车机")
        XCTAssertNil(adopted?.lastUsedAt, "前提：没投出过画面")
        scene.withdraw(Self.camper)
        try await waitUntil("旅行车下线了") { await scene.listed().isEmpty }
        scene.announce(Self.camper)
        try await waitUntil("旅行车又在清单里") { await scene.listed() == [Self.camper.identity] }
        await scene.settle()
        XCTAssertEqual(scene.starts, [], "只存过热点、没投出过画面：不自己连")
        let idle = await scene.controller.snapshot
        XCTAssertNil(idle.session)
    }

    /// 一台不是上次用的、用过的车机就在清单里，把它的「自动连接」从关拨到开：当场连它。
    func testSwitchingAutoConnectOnForAUsedCarThatIsNotTheLastUsedConnectsIt() async throws {
        let scene = Scene()
        try await scene.bothCarsUsedTheCamperLast()
        let key = scene.key(of: Self.wagon)
        await scene.controller.setCarAutoConnect(false, for: key)
        scene.announce(Self.wagon)
        try await waitUntil("宽屏车机在清单里") { await scene.listed() == [Self.wagon.identity] }
        await scene.settle()
        XCTAssertEqual(scene.starts, ["user", "user"], "关着：只列出来")

        await scene.controller.setCarAutoConnect(true, for: key)
        try await scene.waitUntilCasting(Self.wagon)
        XCTAssertEqual(scene.starts, ["user", "user", "auto"])
        await scene.controller.stopCasting()
    }
}
