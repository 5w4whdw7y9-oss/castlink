import CarLifeProtocol
import CastLinkPorts
import Foundation
import XCTest

/// CarLife 发现的纯逻辑：信标发给谁、哪些查询该回。
final class CarLifeDiscoveryTests: XCTestCase {
    private func address(_ name: String, _ address: String, _ prefix: Int) -> LocalAddress {
        LocalAddress(interfaceName: name, address: address, prefixLength: prefix)
    }

    private var hotspot: [LocalAddress] { [address("bridge100", "172.20.10.1", 28)] }
    private var wifi: [LocalAddress] { [address("en0", "192.168.43.10", 24)] }

    // MARK: 报文

    func testWireConstantsMatchTheReferenceImplementation() {
        XCTAssertEqual(CarLifeDiscovery.beaconPort, 7999)
        XCTAssertEqual(CarLifeDiscovery.queryPort, 8999)
        XCTAssertEqual(CarLifeDiscovery.beaconPayload, Data([0x01]))
        XCTAssertEqual(
            String(decoding: CarLifeDiscovery.readyPayload, as: UTF8.self),
            #"{"carlifehost":"carlife","status":"ready"}"#)
        XCTAssertEqual(CarLifeDiscovery.beaconIntervalNanos, 2_000_000_000)
    }

    // MARK: 信标目标

    func testExplicitHostGetsTheOnlyBeacon() {
        XCTAssertEqual(
            CarLifeDiscovery.beaconTargets(explicitHost: "192.168.43.77", localAddresses: wifi),
            ["192.168.43.77"])
    }

    func testClassCNetworkIsSweptAfterTheBroadcasts() {
        let targets = CarLifeDiscovery.beaconTargets(explicitHost: nil, localAddresses: wifi)
        XCTAssertEqual(targets.count, 255, "全局广播 + 网段广播 + 253 台别的主机")
        XCTAssertEqual(
            Array(targets.prefix(4)), ["255.255.255.255", "192.168.43.255", "192.168.43.1", "192.168.43.2"])
        XCTAssertEqual(targets.last, "192.168.43.254")
        XCTAssertFalse(targets.contains("192.168.43.10"), "不发给自己")
        XCTAssertFalse(targets.contains("192.168.43.0"), "网络地址不是主机")
        XCTAssertEqual(Set(targets).count, targets.count, "不重复")
    }

    /// iPhone 个人热点：172.20.10.1/28，车机在 .2 到 .14 之间。
    func testHotspotNetworkIsSweptWithinItsFourteenHosts() {
        let targets = CarLifeDiscovery.beaconTargets(explicitHost: nil, localAddresses: hotspot)
        XCTAssertEqual(
            targets, ["255.255.255.255", "172.20.10.15"] + (2...14).map { "172.20.10.\($0)" })
    }

    func testSmallestSweepableNetworkHasOneOtherHost() {
        let targets = CarLifeDiscovery.beaconTargets(
            explicitHost: nil, localAddresses: [address("en0", "10.0.0.1", 30)])
        XCTAssertEqual(targets, ["255.255.255.255", "10.0.0.3", "10.0.0.2"])
    }

    func testNetworksTooLargeOrWithoutBroadcastAreNotSwept() {
        for prefix in [8, 16, 23, 31, 32] {
            XCTAssertEqual(
                CarLifeDiscovery.beaconTargets(
                    explicitHost: nil, localAddresses: [address("en0", "10.1.2.3", prefix)]),
                ["255.255.255.255"], "/\(prefix) 不逐个扫")
        }
    }

    func testOnlyLocalNetworkInterfacesAreSwept() {
        for name in ["pdp_ip0", "utun3", "tun0", "ipsec0", "lo0", "awdl0", "llw0", "docker0"] {
            XCTAssertEqual(
                CarLifeDiscovery.beaconTargets(
                    explicitHost: nil, localAddresses: [address(name, "10.1.2.3", 24)]),
                ["255.255.255.255"], "\(name) 不是局域网网卡")
        }
        for name in ["en0", "en5", "bridge100", "eth0", "enp0s31f6", "wlan0", "wlp0s20f3"] {
            XCTAssertEqual(
                CarLifeDiscovery.beaconTargets(
                    explicitHost: nil, localAddresses: [address(name, "10.1.2.3", 30)]
                ).count, 3, "\(name) 是局域网网卡")
        }
    }

    func testSeveralNetworksAreSweptInOrderWithoutRepeats() {
        // Wi‑Fi 与有线接在同一个网段上，外加个人热点。
        let targets = CarLifeDiscovery.beaconTargets(
            explicitHost: nil,
            localAddresses: [
                address("en0", "192.168.1.10", 24), address("en5", "192.168.1.20", 24),
                address("bridge100", "172.20.10.1", 28),
            ])
        XCTAssertEqual(targets.count, 1 + 1 + 252 + 1 + 13, "同一网段只扫一遍，本机的两个地址都不发")
        XCTAssertFalse(targets.contains("192.168.1.10"))
        XCTAssertFalse(targets.contains("192.168.1.20"))
        XCTAssertEqual(Set(targets).count, targets.count)
        XCTAssertLessThan(
            try XCTUnwrap(targets.firstIndex(of: "192.168.1.255")),
            try XCTUnwrap(targets.firstIndex(of: "172.20.10.15")), "按网卡顺序")
    }

    func testWithoutLocalAddressesOnlyTheGlobalBroadcastIsLeft() {
        XCTAssertEqual(
            CarLifeDiscovery.beaconTargets(explicitHost: nil, localAddresses: []), ["255.255.255.255"])
        XCTAssertEqual(
            CarLifeDiscovery.beaconTargets(
                explicitHost: nil, localAddresses: [address("en0", "not-an-address", 24)]),
            ["255.255.255.255"])
    }

    // MARK: 各轮的节奏

    private func targets(_ addresses: [LocalAddress], round: Int, explicit: String? = nil) -> [String] {
        CarLifeDiscovery.beaconTargets(explicitHost: explicit, localAddresses: addresses, round: round)
    }

    /// 大网段：广播每轮都发，逐个地址隔一轮发一次。
    func testLargeNetworkIsSweptEveryOtherRoundAndBroadcastEveryRound() {
        for round in [0, 2, 4, 14] {
            XCTAssertEqual(targets(wifi, round: round).count, 255, "第 \(round) 轮：广播 + 逐个地址")
        }
        for round in [1, 3, 13] {
            XCTAssertEqual(
                targets(wifi, round: round), ["255.255.255.255", "192.168.43.255"], "第 \(round) 轮：只有广播")
        }
        XCTAssertEqual(
            targets(wifi, round: 0),
            CarLifeDiscovery.beaconTargets(explicitHost: nil, localAddresses: wifi), "不给轮次就是首轮")
    }

    /// 小网段（个人热点）：每轮都逐个地址发。
    func testSmallNetworkIsSweptEveryRound() {
        for round in 0..<4 {
            XCTAssertEqual(targets(hotspot, round: round).count, 15, "第 \(round) 轮")
        }
    }

    func testSweepRhythmChangesAtThirtyTwoOtherHosts() {
        // /27：30 个主机地址，去掉自己 29 个，不超过 32 → 每轮都发。
        XCTAssertEqual(targets([address("en0", "10.0.0.1", 27)], round: 1).count, 2 + 29)
        // /26：去掉自己 61 个，超过 32 → 隔一轮。
        XCTAssertEqual(targets([address("en0", "10.0.0.1", 26)], round: 1).count, 2)
        XCTAssertEqual(targets([address("en0", "10.0.0.1", 26)], round: 2).count, 2 + 61)
        XCTAssertEqual(CarLifeDiscovery.denseSweepLimit, 32)
    }

    /// 同时连着 Wi‑Fi 和开着热点：各网段按各自的大小走，热点每轮都扫，Wi‑Fi 隔一轮。
    func testEachNetworkKeepsItsOwnRhythm() {
        let both = wifi + hotspot
        XCTAssertEqual(targets(both, round: 0).count, 3 + 253 + 13)
        XCTAssertEqual(
            targets(both, round: 1),
            ["255.255.255.255", "192.168.43.255", "172.20.10.15"] + (2...14).map { "172.20.10.\($0)" })
    }

    func testExplicitHostGetsItsBeaconEveryRound() {
        for round in 0..<4 {
            XCTAssertEqual(targets(wifi, round: round, explicit: "192.168.43.77"), ["192.168.43.77"])
        }
    }

    /// 一次连接（默认 15 秒握手超时）是 8 轮；一次发现最多 15 轮。把总量钉住。
    func testTotalBeaconsPerConnectAttemptAreBounded() {
        func total(_ addresses: [LocalAddress], rounds: Int) -> Int {
            (0..<rounds).reduce(0) { $0 + targets(addresses, round: $1).count }
        }
        XCTAssertEqual(total(wifi, rounds: 8), 1028, "/24 上一次连接")
        XCTAssertEqual(total(hotspot, rounds: 8), 120, "个人热点上一次连接")
        XCTAssertEqual(CarLifeDiscovery.maxBeaconRounds, 15)
        XCTAssertEqual(total(wifi, rounds: CarLifeDiscovery.maxBeaconRounds), 2054, "/24 上一次发现的硬上限")
    }

    // MARK: 查询

    private let query = Data(#"{"carlifehost":"query"}"#.utf8)

    private func answers(
        _ data: Data, from host: String, explicit: String? = nil, on addresses: [LocalAddress]? = nil
    )
        -> Bool
    {
        CarLifeDiscovery.shouldAnswer(
            data, from: host, explicitHost: explicit, localAddresses: addresses ?? wifi)
    }

    func testQueryFromTheLocalNetworkIsAnswered() {
        XCTAssertTrue(answers(query, from: "192.168.43.77"))
        XCTAssertTrue(answers(Data("carlifehost".utf8), from: "192.168.43.1"), "不要求是 JSON，带这个词就算")
        XCTAssertTrue(
            answers(Data(#"{"carlifehost":"x","status":"searching"}"#.utf8), from: "192.168.43.254"))
    }

    func testQueryFromElsewhereIsIgnored() {
        XCTAssertFalse(answers(query, from: "10.0.0.5"), "别的网段")
        XCTAssertFalse(answers(query, from: "192.168.43.10"), "自己")
        XCTAssertFalse(answers(query, from: "192.168.43.255"), "广播地址不是主机")
        XCTAssertFalse(answers(query, from: "192.168.43.0"), "网络地址不是主机")
        XCTAssertFalse(answers(query, from: "car.local"), "不是地址")
        XCTAssertFalse(answers(query, from: "192.168.43.77", on: []), "不知道本机在哪个网段时一律不回")
        XCTAssertFalse(
            answers(query, from: "10.1.2.77", on: [address("pdp_ip0", "10.1.2.3", 24)]), "蜂窝网上的来源")
    }

    func testWithAnExplicitHostOnlyThatHostIsAnswered() {
        XCTAssertTrue(answers(query, from: "192.168.43.77", explicit: "192.168.43.77"))
        XCTAssertFalse(answers(query, from: "192.168.43.78", explicit: "192.168.43.77"))
        XCTAssertTrue(
            answers(query, from: "10.9.9.9", explicit: "10.9.9.9", on: []), "指定了车机就不看本机网段")
    }

    func testPacketsThatAreNotQueriesAreIgnored() {
        XCTAssertFalse(answers(Data(), from: "192.168.43.77"))
        XCTAssertFalse(answers(Data([1]), from: "192.168.43.77"), "别人的信标")
        XCTAssertFalse(answers(Data(#"{"host":"carlife"}"#.utf8), from: "192.168.43.77"))
        XCTAssertFalse(answers(Data([0xFF, 0xFE, 0x00, 0x80]), from: "192.168.43.77"), "不是文本")
    }

    /// 另一台手机回的「准备好了」不再回它，否则两台手机会互相回个没完。
    func testReadyRepliesAreNotBouncedBack() {
        XCTAssertFalse(answers(CarLifeDiscovery.readyPayload, from: "192.168.43.77"))
        XCTAssertFalse(
            answers(Data(#"{ "status" : "ready", "carlifehost" : "other" }"#.utf8), from: "192.168.43.77"))
        XCTAssertTrue(
            answers(Data(#"{"carlifehost":"x","status":"READY?"}"#.utf8), from: "192.168.43.77"),
            "只认确切的 ready")
        XCTAssertTrue(
            answers(Data(#"{"carlifehost":"x","status":1}"#.utf8), from: "192.168.43.77"), "status 不是字符串")
    }

    func testOnlyTheFirstTwoKilobytesOfAQueryAreLookedAt() {
        let padding = Data(repeating: UInt8(ascii: " "), count: CarLifeDiscovery.maxQueryBytes)
        XCTAssertTrue(answers(query + padding, from: "192.168.43.77"), "关键词在前 2048 字节里")
        XCTAssertFalse(answers(padding + query, from: "192.168.43.77"), "关键词在 2048 字节之后")
    }

    // MARK: 地址解析

    func testExtractsTheIPv4HostFromAPeerIdentifier() {
        XCTAssertEqual(CarLifeDiscovery.ipv4Host(in: "192.168.43.77:7999"), "192.168.43.77")
        XCTAssertEqual(CarLifeDiscovery.ipv4Host(in: "192.168.43.77"), "192.168.43.77")
        XCTAssertEqual(
            CarLifeDiscovery.ipv4Host(in: "192.168.043.077:7999"), "192.168.43.77", "前导零去掉：来源地址比对用的是标准写法")
        XCTAssertEqual(CarLifeDiscovery.ipv4Host(in: "0.0.0.0"), "0.0.0.0")
        XCTAssertEqual(CarLifeDiscovery.ipv4Host(in: "255.255.255.255:1"), "255.255.255.255")
        for other in [
            "carlife:auto", "carlife-car:7999", "", ":7999", "192.168.43", "192.168.43.256",
            "192.168.43.77.1",
            "192.168..77", "+1.2.3.4", "1.2.3.-4", "0001.2.3.4", "１.2.3.4", "fe80::1", "[fe80::1]:7999",
            " 1.2.3.4",
            "1.2.3.4 ", "1.2.3", "a.b.c.d",
        ] {
            XCTAssertNil(CarLifeDiscovery.ipv4Host(in: other), "「\(other)」不是 IPv4 地址")
        }
    }

    // MARK: 回应限流

    func testReplyBudgetAllowsThirtyTwoPerSecond() {
        var budget = CarLifeDiscovery.ReplyBudget()
        let start: Int64 = 5_000_000_000
        for index in 0..<32 { XCTAssertTrue(budget.take(nowNanos: start + Int64(index)), "第 \(index + 1) 次") }
        XCTAssertFalse(budget.take(nowNanos: start + 100))
        XCTAssertFalse(budget.take(nowNanos: start + 999_999_999), "同一秒内超出的都不回")
        XCTAssertTrue(budget.take(nowNanos: start + 1_000_000_000), "满一秒后重新计数")
        for _ in 0..<31 { XCTAssertTrue(budget.take(nowNanos: start + 1_000_000_001)) }
        XCTAssertFalse(budget.take(nowNanos: start + 1_000_000_002))
    }

    func testReplyBudgetSurvivesAClockThatStartsAtZeroOrStepsBack() {
        var budget = CarLifeDiscovery.ReplyBudget(perSecond: 2)
        XCTAssertTrue(budget.take(nowNanos: 0))
        XCTAssertTrue(budget.take(nowNanos: 0))
        XCTAssertFalse(budget.take(nowNanos: 0))
        XCTAssertTrue(budget.take(nowNanos: -5), "时间倒退时重新开一个窗口，不卡死")
        var none = CarLifeDiscovery.ReplyBudget(perSecond: 0)
        XCTAssertFalse(none.take(nowNanos: 0))
        XCTAssertFalse(none.take(nowNanos: 2_000_000_000))
    }
}
