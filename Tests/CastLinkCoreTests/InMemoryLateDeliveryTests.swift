import CastLinkPorts
import Foundation
import XCTest

@testable import Simulation

/// 内存连接上「让一头晚收到」（`InMemoryLateDelivery`）：晚的是点到的那一头，另一头照旧；先后不变，结束排在
/// 数据后面；那一头自己关了，还在路上的它收不到；点了端点的只管那些端点；环境变量怎么读；扫端点用的那张表。
///
/// 时延按真实时间走，所以这里只核「谁先谁后」（差着 150 毫秒）和「不早于」，不核「不晚于」。每一条都把规矩
/// 明着给进去，不看环境变量——开着开关扫别的用例时，这里照样是这几条。
final class InMemoryLateDeliveryTests: XCTestCase {
    private static let delay = TimeSpan.milliseconds(150)
    /// 「不早于」留的余量：发的那一刻和这里看的钟不是同一只。
    private static let atLeast = 0.14

    /// 到的先后，记一笔。
    private final class Arrivals: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String] = []

        func note(_ what: String) { lock.withLock { entries.append(what) } }
        var all: [String] { lock.withLock { entries } }
    }

    /// 起一个任务，把这一头收到的逐块记下来。
    private func record(_ transport: any Transport, as name: String, into arrivals: Arrivals) {
        Task {
            for await chunk in transport.incoming {
                arrivals.note("\(name)收到\(String(decoding: chunk, as: UTF8.self))")
            }
        }
    }

    /// 把这一头读到头，收到的逐块给出来。读不到头（结束一直没来）算败，不挂住。
    private func drain(_ transport: any Transport, _ what: String) async throws -> [String] {
        try await withTimeout(what, seconds: 10) {
            var heard: [String] = []
            for await chunk in transport.incoming { heard.append(String(decoding: chunk, as: UTF8.self)) }
            return heard
        }
    }

    private func firstConnection(
        _ listener: any TransportListener, _ what: String
    ) async throws -> any Transport {
        let accepted = try await withTimeout(what, seconds: 10) { () -> (any Transport)? in
            for await transport in listener.connections { return transport }
            return nil
        }
        return try XCTUnwrap(accepted, what)
    }

    // MARK: 晚的是哪一头

    /// 点的是听的那一头：连出去的先发甲、听的后发乙，后发的乙先到——只有听的那一头晚。
    func testTheAcceptedSideHearsLateAndTheDialerHearsAtOnce() async throws {
        let (dialer, accepted) = InMemoryTransport.pair(
            late: InMemoryLateDelivery(side: .accepted, delay: Self.delay))
        let arrivals = Arrivals()
        record(dialer, as: "连出去的", into: arrivals)
        record(accepted, as: "听的", into: arrivals)
        let began = Date()

        try await dialer.send(Data("甲".utf8))
        try await accepted.send(Data("乙".utf8))

        try await waitUntil("两头都收到了") { arrivals.all.count == 2 }
        XCTAssertEqual(arrivals.all, ["连出去的收到乙", "听的收到甲"])
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(began), Self.atLeast, "甲不早于 150 毫秒到")
        await dialer.close()
        await accepted.close()
    }

    /// 点的是连出去的那一头：反过来。
    func testTheDialedSideHearsLateWhenItIsTheOneNamed() async throws {
        let (dialer, accepted) = InMemoryTransport.pair(
            late: InMemoryLateDelivery(side: .dialed, delay: Self.delay))
        let arrivals = Arrivals()
        record(dialer, as: "连出去的", into: arrivals)
        record(accepted, as: "听的", into: arrivals)
        let began = Date()

        try await accepted.send(Data("乙".utf8))
        try await dialer.send(Data("甲".utf8))

        try await waitUntil("两头都收到了") { arrivals.all.count == 2 }
        XCTAssertEqual(arrivals.all, ["听的收到甲", "连出去的收到乙"])
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(began), Self.atLeast, "乙不早于 150 毫秒到")
        await dialer.close()
        await accepted.close()
    }

    /// 没点（规矩给 nil）：和没有这回事一样，发了就到——发完当场关，数据也都在结束前面。
    func testWithNoRuleWhatIsSentIsThereAtOnce() async throws {
        let (dialer, accepted) = InMemoryTransport.pair(late: nil)
        try await dialer.send(Data("甲".utf8))
        await accepted.close()
        let heard = try await drain(accepted, "听的那一头读到头")
        XCTAssertEqual(heard, ["甲"], "它关之前甲已经到了")
        await dialer.close()
    }

    // MARK: 先后和结束

    /// 连着发三块再关：晚到的那一头照发的先后收到三块，然后才是结束。
    func testChunksKeepTheirOrderAndTheEndComesAfterThem() async throws {
        let (dialer, accepted) = InMemoryTransport.pair(
            late: InMemoryLateDelivery(side: .accepted, delay: Self.delay))
        let began = Date()
        for word in ["一", "二", "三"] { try await dialer.send(Data(word.utf8)) }
        await dialer.close()

        let heard = try await drain(accepted, "听的那一头读到头")
        XCTAssertEqual(heard, ["一", "二", "三"])
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(began), Self.atLeast, "结束也不早于 150 毫秒到")
        do {
            try await dialer.send(Data("四".utf8))
            XCTFail("自己关了之后再发，照旧抛错")
        } catch {
            XCTAssertEqual(error as? TransportError, .closed)
        }
        await accepted.close()
    }

    /// 晚收到的那一头自己关了：还在路上的那一块它收不到（真连接上也是这样）；对面当场读到结束。
    func testWhatIsStillOnTheWayIsLostOnceTheLateSideClosesItself() async throws {
        let (dialer, accepted) = InMemoryTransport.pair(
            late: InMemoryLateDelivery(side: .accepted, delay: Self.delay))
        try await dialer.send(Data("甲".utf8))
        await accepted.close()

        let heard = try await drain(accepted, "听的那一头读到头")
        XCTAssertEqual(heard, [], "它自己关了：还在路上的收不到")
        let other = try await drain(dialer, "连出去的那一头读到结束")
        XCTAssertEqual(other, [])
        // 那一块到点的时候没人收了：不出事，后面再发也只是丢掉。
        try await Task.sleep(nanoseconds: 200_000_000)
        try await dialer.send(Data("乙".utf8))
        await dialer.close()
    }

    // MARK: 点端点

    /// 网络上只点了一个端点：连到它的连接晚，连到别的端点的照旧。
    func testOnlyConnectionsToTheNamedEndpointsAreSlowed() async throws {
        let fabric = InMemoryFabric(
            lateDelivery: InMemoryLateDelivery(
                side: .accepted, delay: Self.delay, endpoints: ["phone:10922"]))
        let named = try fabric.listen(on: TransportEndpoint("phone:10922"))
        let other = try fabric.listen(on: TransportEndpoint("phone:10711"))
        let toNamed = try await fabric.connect(to: TransportEndpoint("phone:10922"))
        let toOther = try await fabric.connect(to: TransportEndpoint("phone:10711"))
        let arrivals = Arrivals()
        record(try await firstConnection(named, "点到的端点接进来一条"), as: "点到的端点", into: arrivals)
        record(try await firstConnection(other, "别的端点接进来一条"), as: "别的端点", into: arrivals)
        let began = Date()

        try await toNamed.send(Data("甲".utf8))
        try await toOther.send(Data("乙".utf8))

        try await waitUntil("两条都收到了") { arrivals.all.count == 2 }
        XCTAssertEqual(arrivals.all, ["别的端点收到乙", "点到的端点收到甲"])
        // 只核先后不够：两条都不晚的时候，两个读的任务谁先记上是碰运气的。
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(began), Self.atLeast, "甲不早于 150 毫秒到")
        await toNamed.close()
        await toOther.close()
        await named.close()
        await other.close()
    }

    /// 一条规矩管哪些连接：没点端点是全部；点了的只管那几个；用例里直接成对的那种叫 `direct`；晚 0 毫秒是没开。
    func testWhichConnectionsARuleCovers() {
        let everything = InMemoryLateDelivery(delay: .milliseconds(30))
        XCTAssertTrue(everything.applies(to: "phone:10922"))
        XCTAssertTrue(everything.applies(to: nil))

        let some = InMemoryLateDelivery(delay: .milliseconds(30), endpoints: ["phone:10922", "direct"])
        XCTAssertTrue(some.applies(to: "phone:10922"))
        XCTAssertFalse(some.applies(to: "phone:10711"))
        XCTAssertTrue(some.applies(to: nil), "直接成对的叫 direct")
        XCTAssertFalse(
            InMemoryLateDelivery(delay: .milliseconds(30), endpoints: ["phone:10922"]).applies(to: nil))

        XCTAssertFalse(InMemoryLateDelivery(delay: .milliseconds(0)).applies(to: "phone:10922"))
    }

    // MARK: 环境变量

    func testReadingTheSwitchFromTheEnvironment() {
        XCTAssertNil(InMemoryLateDelivery.from(environment: [:]), "没设：不开")
        XCTAssertNil(InMemoryLateDelivery.from(environment: ["CASTLINK_LATE_MS": "0"]))
        XCTAssertNil(InMemoryLateDelivery.from(environment: ["CASTLINK_LATE_MS": "三十"]))
        XCTAssertNil(
            InMemoryLateDelivery.from(environment: ["CASTLINK_LATE_SIDE": "dialed"]), "没给毫秒数：不开")

        XCTAssertEqual(
            InMemoryLateDelivery.from(environment: ["CASTLINK_LATE_MS": "30"]),
            InMemoryLateDelivery(side: .accepted, delay: .milliseconds(30)), "默认是听的那一头、全部端点")
        XCTAssertEqual(
            InMemoryLateDelivery.from(environment: ["CASTLINK_LATE_MS": "30", "CASTLINK_LATE_SIDE": ""]),
            InMemoryLateDelivery(side: .accepted, delay: .milliseconds(30)))
        XCTAssertEqual(
            InMemoryLateDelivery.from(environment: [
                "CASTLINK_LATE_MS": "45", "CASTLINK_LATE_SIDE": "dialed",
                "CASTLINK_LATE_ENDPOINT": " phone:10922 , car:10930,,",
            ]),
            InMemoryLateDelivery(
                side: .dialed, delay: .milliseconds(45), endpoints: ["phone:10922", "car:10930"]))
    }

    // MARK: 扫端点用的那张表

    /// 八个任务同时往表里添：一行不少、行与行不搅在一起；直接成对的记 `direct`。
    func testTheEndpointListKeepsWholeLinesWhenManyWriteAtOnce() async throws {
        let path = NSTemporaryDirectory() + "castlink-endpoints-\(UUID().uuidString).txt"
        defer { try? FileManager.default.removeItem(atPath: path) }
        await withTaskGroup(of: Void.self) { group in
            for writer in 0..<8 {
                group.addTask {
                    for _ in 0..<50 { EndpointList.append("host-\(writer):10922", to: path) }
                }
            }
        }
        EndpointList.append(nil, to: path)

        let lines = try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.count, 401)
        XCTAssertEqual(Set(lines), Set((0..<8).map { "host-\($0):10922" } + ["direct"]))
        for writer in 0..<8 {
            XCTAssertEqual(lines.filter { $0 == "host-\(writer):10922" }.count, 50)
        }
    }
}
