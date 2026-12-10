import CastLinkCore
import CastLinkPorts
import Simulation
import XCTest

@testable import CastLinkAppCore

/// 「用过的车机」那张表的存法：最近用的在前，最多留 `RememberedCars.limit` 台，挤掉了谁说得出来。
final class RememberedCarsTests: XCTestCase {
    private static let easyConn = SinkID("easyconn.reverse")

    private static func peer(
        _ identity: String?, name: String = "试驾车", at endpoint: String = "192.168.43.1:10930"
    )
        -> DiscoveredPeer
    {
        DiscoveredPeer(id: endpoint, name: name, sinkID: easyConn, identity: identity)
    }

    private static func time(_ seconds: TimeInterval) -> Date {
        Date(timeIntervalSince1970: 1_800_000_000 + seconds)
    }

    /// 投出过画面的车机记进表里：协议、身份、名字、那一刻、那一次的端点。再用一次，挪到最前，名字、时刻、
    /// 端点都换成新的；表里还是一项。
    func testUsingACarPutsItFirstWithItsLatestNameTimeAndEndpoint() throws {
        let cars = RememberedCars(store: InMemoryKeyValueStore())
        XCTAssertEqual(cars.all(), [])
        XCTAssertEqual(cars.used(Self.peer("HU-1", name: "一号"), at: Self.time(10)), [])
        XCTAssertEqual(cars.used(Self.peer("HU-2", name: "二号"), at: Self.time(20)), [])
        XCTAssertEqual(cars.all().map(\.identity), ["HU-2", "HU-1"], "最近用的在前")

        let moved = Self.peer("HU-1", name: "一号（改名）", at: "192.168.43.7:10930")
        XCTAssertEqual(cars.used(moved, at: Self.time(30)), [])
        let first = try XCTUnwrap(cars.all().first)
        XCTAssertEqual(
            first,
            RememberedCar(
                sinkID: "easyconn.reverse", identity: "HU-1", name: "一号（改名）", lastUsedAt: Self.time(30),
                endpoint: "192.168.43.7:10930"))
        XCTAssertEqual(first.key, "easyconn.reverse|HU-1", "键就是名下存东西用的那一个")
        XCTAssertTrue(first.matches(moved))
        XCTAssertEqual(cars.all().count, 2, "还是一项，不是多一项")
    }

    /// 没有稳定身份的记不了（下次认不出来）：返回 nil，表不动。
    func testACarWithoutAStableIdentityIsNotRemembered() {
        let cars = RememberedCars(store: InMemoryKeyValueStore())
        XCTAssertNil(cars.used(Self.peer(nil), at: Self.time(0)))
        XCTAssertEqual(cars.all(), [])
    }

    /// 表满了再记一台：最久没用的那一台被挤掉，而且说得出是谁——叫的人要把它名下存的东西一起清。
    func testBeyondTheLimitTheLeastRecentlyUsedIsPushedOutAndNamed() throws {
        XCTAssertEqual(RememberedCars.limit, 32)
        let cars = RememberedCars(store: InMemoryKeyValueStore())
        for index in 1...RememberedCars.limit {
            XCTAssertEqual(cars.used(Self.peer("HU-\(index)"), at: Self.time(Double(index))), [], "\(index)")
        }
        // 最早的那一台刚又用过：被挤掉的该是第二早的。
        XCTAssertEqual(cars.used(Self.peer("HU-1"), at: Self.time(100)), [])
        let pushedOut = try XCTUnwrap(cars.used(Self.peer("HU-33"), at: Self.time(200)))
        XCTAssertEqual(pushedOut.map(\.identity), ["HU-2"])
        XCTAssertEqual(cars.all().count, RememberedCars.limit)
        XCTAssertEqual(cars.all().first?.identity, "HU-33")
        XCTAssertFalse(cars.all().contains { $0.identity == "HU-2" })
        XCTAssertTrue(cars.all().contains { $0.identity == "HU-1" })
    }

    /// 刚给它存了热点、还没投成过的：补一台没有时刻的，排在最前；已经记着的不动。
    func testAdoptingPutsACarWithoutATimeFirstAndLeavesKnownCarsAlone() {
        let cars = RememberedCars(store: InMemoryKeyValueStore())
        cars.used(Self.peer("HU-1", name: "一号"), at: Self.time(10))
        XCTAssertEqual(
            cars.adopt(sinkID: "easyconn.reverse", identity: "HU-NEW", name: "", endpoint: nil), [])
        XCTAssertEqual(cars.all().map(\.identity), ["HU-NEW", "HU-1"])
        XCTAssertNil(cars.all().first?.lastUsedAt, "没投成过：没有时刻")
        XCTAssertEqual(cars.all().first?.name, "")

        XCTAssertNil(cars.adopt(sinkID: "easyconn.reverse", identity: "HU-1", name: "别的名字"), "已经记着：不动")
        XCTAssertEqual(cars.all().last?.name, "一号")
        XCTAssertEqual(cars.all().last?.lastUsedAt, Self.time(10))
    }

    /// 表满时补一台：挤掉排在最后的（最久没碰的）那一台，说出来由叫的人把它名下的东西删掉。
    func testAdoptingIntoAFullTablePushesOutTheLeastRecentlyTouched() {
        let cars = RememberedCars(store: InMemoryKeyValueStore())
        for index in 1...RememberedCars.limit {
            cars.used(Self.peer("HU-\(index)"), at: Self.time(Double(index)))
        }
        let pushedOut = cars.adopt(
            sinkID: "easyconn.reverse", identity: "HU-NEW", name: "新车", endpoint: "192.168.9.1:10930")
        XCTAssertEqual(pushedOut?.map(\.identity), ["HU-1"], "挤掉最久没碰的那一台")
        XCTAssertEqual(cars.all().first?.identity, "HU-NEW")
        XCTAssertEqual(cars.all().first?.endpoint, "192.168.9.1:10930")
        XCTAssertEqual(cars.all().count, RememberedCars.limit)
    }

    /// 忘掉一台：只没它；本来就没记着的说没有。全忘光之后存储里那个键也没了。
    func testForgettingRemovesOnlyThatCar() {
        let backing = InMemoryKeyValueStore()
        let cars = RememberedCars(store: backing)
        cars.used(Self.peer("HU-1"), at: Self.time(10))
        cars.used(Self.peer("HU-2"), at: Self.time(20))
        XCTAssertTrue(cars.forget(key: "easyconn.reverse|HU-1"))
        XCTAssertEqual(cars.all().map(\.identity), ["HU-2"])
        XCTAssertFalse(cars.forget(key: "easyconn.reverse|HU-1"))
        XCTAssertTrue(cars.forget(key: "easyconn.reverse|HU-2"))
        XCTAssertNil(backing.data(forKey: RememberedCars.key))
    }

    /// 存在键值存储里：换一个实例读得回来；存档读不懂就当没有。
    func testWhatIsRememberedSurvivesANewInstanceAndGarbageReadsAsNothing() {
        let backing = InMemoryKeyValueStore()
        RememberedCars(store: backing).used(Self.peer("HU-1", name: "一号"), at: Self.time(10))
        XCTAssertEqual(RememberedCars(store: backing).all().map(\.name), ["一号"])
        backing.set(Data("不是这张表".utf8), forKey: RememberedCars.key)
        XCTAssertEqual(RememberedCars(store: backing).all(), [])
    }
}
