import CastLinkCore
import CastLinkPorts
import EasyConnProtocol
import Foundation
import XCTest

@testable import EasyConnSink
@testable import Simulation

private let easyConnType = ServiceType("_EasyConn._tcp")
private let announcedCarID = ServiceInstanceID(name: "EasyConn", type: easyConnType)

private func wifi(_ address: String, prefix: Int = 24, on interface: String = "en0") -> LocalAddress {
    LocalAddress(interfaceName: interface, address: address, prefixLength: prefix)
}

extension EasyConnReverseSink {
    /// 找一遍整个网段（不收集进度回调的简写）。
    func scanForReceivers() async -> ReceiverScanOutcome {
        await scanForReceivers(.wholeNetwork) { _ in }
    }
}

// MARK: - 该探哪些地址

final class EasyConnProbeCandidatesTests: XCTestCase {
    private func candidates(_ local: [LocalAddress], remembered: [String] = []) -> [String] {
        EasyConnProbeCandidates.endpoints(local: local, remembered: remembered, invitePort: 10930)
    }

    /// 手机连着车机的热点：探网段的第一个地址（车机开热点时自己就在那儿）。
    func testOnSomeoneElsesNetworkTheFirstAddressOfTheSubnetIsTried() {
        XCTAssertEqual(candidates([wifi("192.168.43.20")]), ["192.168.43.1:10930"])
        XCTAssertEqual(candidates([wifi("10.0.5.77", prefix: 22)]), ["10.0.4.1:10930"], "按前缀长度算网段")
        XCTAssertEqual(candidates([wifi("192.168.1.130", prefix: 25)]), ["192.168.1.129:10930"])
    }

    /// 手机自己开着热点（本机是网段的第一个地址，苹果的个人热点是 172.20.10.1/28）：车机是连进来的某一台，
    /// 其余 13 个地址逐个试。
    func testOnThePhonesOwnHotspotEveryOtherAddressIsTried() {
        let tried = candidates([wifi("172.20.10.1", prefix: 28, on: "bridge100")])
        XCTAssertEqual(tried, (2...14).map { "172.20.10.\($0):10930" })
    }

    /// 本机是第一个地址、网段又大：不逐个扫。
    func testALargeSubnetIsNeverSwept() {
        XCTAssertEqual(candidates([wifi("192.168.5.1")]), [])
        XCTAssertEqual(candidates([wifi("192.168.5.1", prefix: 27)]), [], "30 台也不扫，只扫至多 14 台的")
    }

    /// 蜂窝（点对点，前缀 32）、运营商的大网段、公网地址、自己给自己配的地址：都不是车机所在的局域网，不探。
    func testAddressesThatAreNotALocalNetworkAreIgnored() {
        XCTAssertEqual(candidates([wifi("10.20.30.40", prefix: 32, on: "pdp_ip0")]), [])
        XCTAssertEqual(candidates([wifi("10.20.30.40", prefix: 8, on: "pdp_ip0")]), [])
        XCTAssertEqual(
            candidates([wifi("10.20.30.40", prefix: 24, on: "pdp_ip0")]), [], "运营商分的 10.x、前缀又正常：看网卡")
        XCTAssertEqual(candidates([wifi("10.8.0.2", prefix: 24, on: "utun3")]), [], "VPN 隧道也不是车机所在的局域网")
        XCTAssertEqual(candidates([wifi("100.72.1.9", prefix: 24)]), [], "运营商网段不是私有地址")
        XCTAssertEqual(candidates([wifi("8.8.4.4", prefix: 24)]), [])
        XCTAssertEqual(candidates([wifi("169.254.3.7", prefix: 16)]), [])
        XCTAssertEqual(candidates([wifi("172.32.0.9", prefix: 24)]), [], "172.16–172.31 之外不是私有地址")
        XCTAssertEqual(candidates([wifi("192.168.1.2", prefix: 31)]), [])
        XCTAssertEqual(candidates([wifi("不是地址")]), [])
        XCTAssertEqual(candidates([]), [])
    }

    /// 以前连成功过的排在最前，但只有还在本机现在的某个网段里才试；本机自己的地址不试；重复的只试一次。
    func testRememberedEndpointsComeFirstWhileTheyAreStillOnTheLocalNetwork() {
        let local = [wifi("192.168.43.20")]
        XCTAssertEqual(
            candidates(local, remembered: ["192.168.43.77:10930"]),
            ["192.168.43.77:10930", "192.168.43.1:10930"])
        XCTAssertEqual(
            candidates(local, remembered: ["192.168.43.1:10930"]), ["192.168.43.1:10930"], "和算出来的是同一个")
        XCTAssertEqual(
            candidates(local, remembered: ["192.168.43.1:10931"]),
            ["192.168.43.1:10931", "192.168.43.1:10930"], "记着的端口不一样，两个都试")
        XCTAssertEqual(
            candidates(local, remembered: ["192.168.1.5:10930", "car.local:10930", "192.168.43.20:10930"]),
            ["192.168.43.1:10930"], "别的网段的、主机名、本机自己的地址都不试")
        XCTAssertEqual(
            candidates(local, remembered: ["192.168.43.0:10930", "192.168.43.255:10930"]),
            ["192.168.43.1:10930"], "网络地址和广播地址不是主机")
        XCTAssertEqual(
            candidates(local, remembered: ["192.168.43.9:10930", "192.168.43.8:10930"]),
            ["192.168.43.9:10930", "192.168.43.8:10930", "192.168.43.1:10930"], "记着的按原来的先后")
    }

    /// 本机在几个网段上：各探各的，按地址表的次序；一共不超过 16 个。
    func testEverySubnetIsCoveredUpToTheLimit() {
        let local = [wifi("192.168.43.20"), wifi("10.20.30.40", prefix: 32, on: "pdp_ip0"), wifi("10.1.1.9")]
        XCTAssertEqual(candidates(local), ["192.168.43.1:10930", "10.1.1.1:10930"])
        let many = candidates(
            [wifi("172.20.10.1", prefix: 28, on: "bridge100"), wifi("192.168.7.1", prefix: 28)],
            remembered: ["172.20.10.9:10930"])
        XCTAssertEqual(many.count, 16)
        XCTAssertEqual(many.first, "172.20.10.9:10930")
        XCTAssertEqual(Set(many).count, 16, "没有重复")
    }

    // MARK: 整个网段

    private func whole(_ local: [LocalAddress], remembered: [String] = []) -> [String] {
        EasyConnProbeCandidates.wholeNetwork(local: local, remembered: remembered, invitePort: 10930)
    }

    private func hosts(_ prefix: String, _ range: ClosedRange<Int>, except own: Int? = nil) -> Set<String> {
        Set(range.filter { $0 != own }.map { "\(prefix).\($0):10930" })
    }

    /// 一个 /24：除了本机自己，每一个能分给主机的地址（253 个）；网络地址和广播地址不是主机。车机多半在的
    /// 那一个排在最前，别的从小到大。
    func testTheWholeNetworkIsEveryOtherHostOfTheSubnet() {
        let tried = whole([wifi("192.168.43.20")])
        XCTAssertEqual(tried.count, 253)
        XCTAssertEqual(Set(tried), hosts("192.168.43", 1...254, except: 20))
        XCTAssertEqual(Array(tried.prefix(4)), [1, 2, 3, 4].map { "192.168.43.\($0):10930" })
        XCTAssertEqual(tried.last, "192.168.43.254:10930")
        // 记着的排在最前，不重复。
        let remembering = whole([wifi("192.168.43.20")], remembered: ["192.168.43.77:10930"])
        XCTAssertEqual(remembering.count, 253)
        XCTAssertEqual(Array(remembering.prefix(3)), [77, 1, 2].map { "192.168.43.\($0):10930" })
    }

    /// 比 /24 小的网段：就是它的每一个主机地址。手机自己开着热点（/28）是别的 13 个，和小范围那一遍一样。
    func testASmallSubnetIsSweptWhole() {
        XCTAssertEqual(
            Set(whole([wifi("192.168.1.130", prefix: 25)])), hosts("192.168.1", 129...254, except: 130))
        XCTAssertEqual(whole([wifi("192.168.1.1", prefix: 30)]), ["192.168.1.2:10930"])
        let hotspot = [wifi("172.20.10.1", prefix: 28, on: "bridge100")]
        XCTAssertEqual(whole(hotspot), candidates(hotspot), "个人热点：小范围那一遍已经是整个网段")
        XCTAssertEqual(whole(hotspot).count, 13)
    }

    /// 比 /24 大的网段：只算本机自己所在的那个 /24（外加车机多半在的那个网段头一个地址），不扫整个网段。
    func testALargerSubnetIsOnlySweptAcrossThePhonesOwnSlash24() {
        let wide = whole([wifi("10.0.5.77", prefix: 16)])
        XCTAssertEqual(wide.count, 254)
        XCTAssertEqual(wide.first, "10.0.0.1:10930", "网段的头一个地址照旧先试")
        XCTAssertEqual(Set(wide.dropFirst()), hosts("10.0.5", 1...254, except: 77))
        XCTAssertEqual(
            Set(whole([wifi("10.0.5.77", prefix: 22)]).dropFirst()), hosts("10.0.5", 1...254, except: 77))
        // 本机在大网段的头一个、最后一个 /24 里：大网段自己的网络地址、广播地址不算主机。
        XCTAssertEqual(Set(whole([wifi("10.0.0.9", prefix: 16)])), hosts("10.0.0", 1...254, except: 9))
        let last = whole([wifi("10.0.255.9", prefix: 16)])
        XCTAssertEqual(Set(last.dropFirst()), hosts("10.0.255", 1...254, except: 9))
        XCTAssertFalse(last.contains("10.0.255.255:10930"))
        XCTAssertFalse(last.contains("10.0.255.0:10930"))
    }

    /// 一共不超过 254 个：手机在两个网段上（Wi‑Fi 加一块别的局域网网卡），车机多半在的那几个先占位，其余按
    /// 网段的先后填到 254 为止。
    func testTheWholeNetworkNeverExceeds254Addresses() {
        XCTAssertEqual(EasyConnProbeCandidates.wholeNetworkLimit, 254)
        let two = whole([wifi("192.168.43.20"), wifi("10.1.1.9", on: "en1")])
        XCTAssertEqual(two.count, 254)
        XCTAssertEqual(Set(two).count, 254, "没有重复")
        XCTAssertEqual(Array(two.prefix(2)), ["192.168.43.1:10930", "10.1.1.1:10930"])
        XCTAssertEqual(Set(two.dropFirst(2)), hosts("192.168.43", 2...254, except: 20), "头一个网段填满，第二个只有那一个")
        let three = whole(
            [
                wifi("192.168.43.20"), wifi("10.1.1.9", on: "en1"),
                wifi("172.20.10.1", prefix: 28, on: "bridge100"),
            ],
            remembered: ["192.168.43.77:10930", "192.168.43.77:10931"])
        XCTAssertEqual(three.count, 254)
        XCTAssertEqual(Set(three).count, 254)
    }

    /// 蜂窝、VPN、公网地址、自己给自己配的地址：整个网段那一遍也一个都不探。和局域网混在一起时只探局域网的。
    func testTheWholeNetworkNeverCoversAnythingButAPrivateLocalNetwork() {
        for address in [
            wifi("10.20.30.40", prefix: 32, on: "pdp_ip0"), wifi("10.20.30.40", prefix: 8, on: "pdp_ip0"),
            wifi("10.20.30.40", prefix: 24, on: "pdp_ip0"), wifi("10.8.0.2", prefix: 24, on: "utun3"),
            wifi("100.72.1.9", prefix: 24), wifi("8.8.4.4", prefix: 24), wifi("169.254.3.7", prefix: 16),
            wifi("172.32.0.9", prefix: 24), wifi("192.168.1.2", prefix: 31), wifi("不是地址"),
        ] {
            XCTAssertEqual(
                whole([address]), [], "\(address.interfaceName) \(address.address)/\(address.prefixLength)")
        }
        XCTAssertEqual(whole([]), [])
        let mixed = whole([
            wifi("10.20.30.40", prefix: 24, on: "pdp_ip0"), wifi("192.168.43.20"),
            wifi("8.8.4.4", prefix: 24),
            wifi("10.8.0.2", prefix: 24, on: "utun3"),
        ])
        XCTAssertEqual(Set(mixed), hosts("192.168.43", 1...254, except: 20))
        // 记着的端点不在局域网网段里的也不试。
        XCTAssertEqual(
            whole([wifi("10.20.30.40", prefix: 24, on: "pdp_ip0")], remembered: ["10.20.30.1:10930"]), [])
    }
}

// MARK: - 浏览到的和探测到的合成一份

final class ProbeLedgerTests: XCTestCase {
    private let sinkID = SinkID("easyconn.reverse")
    private let car = "192.168.43.1:10930"

    private func announced(_ id: String, name: String = "车机甲") -> DiscoveredPeer {
        DiscoveredPeer(id: id, name: name, sinkID: sinkID, identity: "HU-0001")
    }

    /// 头一回连上报上线：来源是探测到的，没有身份，名字里带地址。之后每轮都连得上，不重复报。
    func testAReachedEndpointAppearsOnceAsAProbedPeer() {
        var ledger = ProbeLedger(sinkID: sinkID)
        let expected = DiscoveredPeer(id: car, name: "车机（192.168.43.1）", sinkID: sinkID, origin: .probed)
        XCTAssertEqual(ledger.reached(car), [.appeared(expected)])
        XCTAssertNil(expected.identity)
        XCTAssertEqual(ledger.roundFinished(tried: [car], reachable: [car]), [])
        XCTAssertEqual(ledger.reached(car), [])
        XCTAssertEqual(ledger.roundFinished(tried: [car], reachable: [car]), [])
    }

    /// 连着两轮连不上才报下线；中间连上过一次就重新数。
    func testAProbedPeerIsGoneAfterTwoMissesInARow() {
        var ledger = ProbeLedger(sinkID: sinkID)
        _ = ledger.reached(car)
        XCTAssertEqual(ledger.roundFinished(tried: [car], reachable: [car]), [])
        XCTAssertEqual(ledger.roundFinished(tried: [car], reachable: []), [], "一轮没连上，先不报")
        XCTAssertEqual(ledger.reached(car), [], "又连上了，不是新上线")
        XCTAssertEqual(ledger.roundFinished(tried: [car], reachable: [car]), [])
        XCTAssertEqual(ledger.roundFinished(tried: [car], reachable: []), [], "重新数：这是第一轮")
        XCTAssertEqual(ledger.roundFinished(tried: [car], reachable: []), [.disappeared(id: car)])
        XCTAssertEqual(ledger.roundFinished(tried: [car], reachable: []), [], "已经报过下线")
        XCTAssertEqual(ledger.reached(car).count, 1, "再连上是重新上线")
    }

    /// 这一轮没探到的那一台不记「没连上」：小范围的一遍不探整个网段里找到的那一台，不能两遍就当它没了。
    func testAPeerThatWasNotTriedThisRoundIsNotCountedAsMissed() {
        var ledger = ProbeLedger(sinkID: sinkID)
        let elsewhere = "192.168.43.57:10930"
        _ = ledger.reached(elsewhere)
        for _ in 0..<3 { XCTAssertEqual(ledger.roundFinished(tried: [car], reachable: []), []) }
        XCTAssertEqual(ledger.roundFinished(tried: [car, elsewhere], reachable: []), [], "探了没连上：头一回")
        XCTAssertEqual(
            ledger.roundFinished(tried: [car, elsewhere], reachable: []), [.disappeared(id: elsewhere)])
    }

    /// 浏览到了同一个端点：让位，报成更新（来源、名字、身份换成浏览到的）。之后探测的结果不算。
    func testAnAnnouncedPeerAtTheSameEndpointTakesOver() {
        var ledger = ProbeLedger(sinkID: sinkID)
        _ = ledger.reached(car)
        XCTAssertTrue(ledger.nothingAnnounced)
        XCTAssertEqual(ledger.announced(.appeared(announced(car))), [.updated(announced(car))])
        XCTAssertFalse(ledger.nothingAnnounced)
        XCTAssertEqual(ledger.reached("192.168.43.9:10930"), [], "有浏览到的了，探测的结果不算")
        XCTAssertEqual(ledger.roundFinished(tried: [car], reachable: []), [])
        XCTAssertEqual(ledger.announced(.disappeared(id: car)), [.disappeared(id: car)])
        XCTAssertTrue(ledger.nothingAnnounced, "浏览到的都下线了，该重新探测")
        XCTAssertEqual(ledger.reached(car).count, 1, "下线之后再探测到，重新上线")
    }

    /// 浏览到的是另一个端点：它上线，探测到的那几台撤掉（探测停了，没人再盯着它们）。
    func testAnAnnouncedPeerElsewhereRetiresTheProbedOnes() {
        var ledger = ProbeLedger(sinkID: sinkID)
        _ = ledger.reached("192.168.43.9:10930")
        _ = ledger.reached(car)
        let other = announced("192.168.43.77:10930")
        XCTAssertEqual(
            ledger.announced(.appeared(other)),
            [.appeared(other), .disappeared(id: car), .disappeared(id: "192.168.43.9:10930")])
        let renamed = announced("192.168.43.77:10930", name: "新名字")
        XCTAssertEqual(ledger.announced(.updated(renamed)), [.updated(renamed)])
        XCTAssertEqual(ledger.announced(.disappeared(id: "192.168.43.5:10930")), [], "没报过的下线不转")
    }
}

// MARK: - 忙不忙

final class ConnectActivityTests: XCTestCase {
    /// 从开始连到连接失败、或连成的会话收尾，都算忙；握手走完之前不算「连着」。
    func testBusyFromTheStartButEstablishedOnlyAfterTheHandshake() {
        let activity = ConnectActivity()
        XCTAssertFalse(activity.isBusy)
        XCTAssertEqual(activity.establishedEndpoints, [])

        let first = activity.begin("192.168.43.1:10930")
        XCTAssertTrue(activity.isBusy)
        XCTAssertEqual(activity.establishedEndpoints, [], "还在握手：不知道连不连得上")
        activity.established(first)
        XCTAssertEqual(activity.establishedEndpoints, ["192.168.43.1:10930"])

        let second = activity.begin("192.168.43.9:10930")
        activity.end(second)
        activity.end(second)
        XCTAssertTrue(activity.isBusy, "另一次连接失败了，这一条会话还连着；记号多还一次无妨")
        XCTAssertEqual(activity.establishedEndpoints, ["192.168.43.1:10930"])

        activity.end(first)
        XCTAssertFalse(activity.isBusy)
        XCTAssertEqual(activity.establishedEndpoints, [])
        activity.established(first)
        XCTAssertEqual(activity.establishedEndpoints, [], "已经收尾的不会再变成连着")
    }
}

// MARK: - 持续发现里应要求找一遍

/// 没有浏览到车机时，用户点一下「扫描整个网段」找一遍（`EasyConnReverseSink.scanForReceivers()`）。**不自己找。**
///
/// 网络是内存里的，时间是虚拟时钟。「车机」是一个只在邀请口上听着的监听口，记下每条连进来的连接收到了几个
/// 字节——探测只建连接、不发字节。
final class EasyConnProbingTests: XCTestCase {
    private static let car = "192.168.43.1:10930"

    private struct Rig {
        let wire = InMemoryFabric()
        let fabric: ProbedFabric
        let clock = VirtualClock()
        let notes = RecordingNotes()
        let directory = InMemoryServiceDirectory()
        let addresses = VirtualLocalAddresses()
        let connectivity = VirtualConnectivityMonitor()
        let env: RuntimeEnv

        init() {
            fabric = ProbedFabric(wire)
            env = RuntimeEnv(
                clock: clock, random: DeterministicRandom(), fabric: fabric, connectivity: connectivity,
                serviceBrowser: directory, localAddresses: addresses, notes: notes)
        }

        /// 手机连上了车机的热点。
        func joinTheCarsHotspot(as address: String = "192.168.43.20") {
            addresses.set([wifi(address)])
        }

        func sink(
            remembered: [String] = [], pinned: Bool = false, memory: EasyConnEndpointMemory? = nil
        ) -> EasyConnReverseSink {
            EasyConnReverseSink(
                livenessTimeout: nil, pinsInviteToPeerSubnet: pinned,
                rememberedAddresses: { remembered }, endpointMemory: memory)
        }

        /// 开始持续发现，把事件一条条收下来。
        func watch(_ sink: EasyConnReverseSink) -> Watch {
            Watch(sink.peerEvents(env: env))
        }

        /// 时钟上挂着的定时器各还有多久到点，正好是这些（秒）。
        func timers(_ seconds: [Int64], _ what: String) async throws {
            let clock = self.clock
            let expected = seconds.sorted().map { TimeSpan.seconds($0) }
            try await waitUntil(what, timeoutSeconds: 10) { clock.pendingDelays == expected }
        }

        func announce(at address: String) {
            directory.publish(
                ServiceInstance(
                    id: announcedCarID, addresses: [address], port: 49850,
                    txt: ["ec_name": "车机甲", "huid": "HU-0001", "port": "10930"]))
        }

        var rounds: [String] {
            notes.notes(about: "easyconn.probe.round").map {
                "tried=\($0["tried"] ?? "?") reachable=\($0["reachable"] ?? "?")"
            }
        }

        /// 每一遍记的是哪一种范围、探了几个。
        var reaches: [String] {
            notes.notes(about: "easyconn.probe.round").map {
                "\($0["reach"] ?? "?") \($0["candidates"] ?? "?")"
            }
        }
    }

    /// 找整个网段的一遍：另起任务去叫，进度一条条收下来。
    private func sweep(_ sink: EasyConnReverseSink) -> (
        asking: Task<ReceiverScanOutcome, Never>, progress: Reports
    ) {
        let reports = Reports()
        return (Task { await sink.scanForReceivers(.wholeNetwork) { reports.add($0) } }, reports)
    }

    private func probed(_ endpoint: String) -> DiscoveredPeer {
        let host = String(endpoint.split(separator: ":")[0])
        return DiscoveredPeer(
            id: endpoint, name: "车机（\(host)）", sinkID: SinkID("easyconn.reverse"), origin: .probed)
    }

    /// 找一遍，等它找完（卡着的探测要用例把钟推过去的，另起任务去叫，不走这里）。
    private func scan(_ sink: EasyConnReverseSink) async throws -> ReceiverScanOutcome {
        try await withTimeout("找完一遍", seconds: 10) { await sink.scanForReceivers() }
    }

    // MARK: 不叫不找

    /// 没人叫的时候不碰网络：车机就在网段的第一个地址上听着，订阅了、时间过去半分钟、网络有过动静，一条连接
    /// 都没发起，时钟上也没挂定时器（原来开着实验开关时一订阅就探、之后每 2–15 秒一轮）。
    func testNothingIsProbedUntilSomeoneAsks() async throws {
        let rig = Rig()
        rig.joinTheCarsHotspot()
        let car = try BareListener(on: rig.wire, at: Self.car)
        let watch = rig.watch(rig.sink())
        rig.clock.advance(by: .seconds(30))
        rig.connectivity.set(.up)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(rig.fabric.attempts, [], "没人叫：没去连任何地址")
        XCTAssertEqual(watch.events, [])
        XCTAssertEqual(rig.rounds, [])
        XCTAssertEqual(rig.clock.pendingDelays, [], "时钟上不挂定时器")
        let seen = await car.visits
        XCTAssertEqual(seen, [])
        XCTAssertEqual(rig.notes.notes(about: "easyconn.discovery.started").map { $0["probing"] }, ["manual"])
        watch.stop()
    }

    /// 没在找车机（没有发现流开着）时叫：没处报找到的，答「没在找」，不碰网络。运行环境没给本机地址表的那种
    /// 发现流不带这一手，也一样。
    func testAskingWhileNothingIsSearchingIsAnsweredAtOnce() async throws {
        let rig = Rig()
        rig.joinTheCarsHotspot()
        let sink = rig.sink()
        let idle = try await scan(sink)
        XCTAssertEqual(idle, ReceiverScanOutcome(notScanned: .notSearching))

        let bare = RuntimeEnv(
            clock: rig.clock, random: DeterministicRandom(), fabric: rig.fabric,
            serviceBrowser: rig.directory,
            notes: rig.notes)
        let watch = Watch(sink.peerEvents(env: bare))
        let blind = try await scan(sink)
        XCTAssertEqual(blind, ReceiverScanOutcome(notScanned: .notSearching))
        XCTAssertEqual(rig.notes.notes(about: "easyconn.discovery.started").map { $0["probing"] }, ["off"])
        XCTAssertEqual(rig.fabric.attempts, [])
        watch.stop()

        // 发现流停了之后再叫：又没处报了。
        let stopped = rig.watch(sink)
        stopped.stop()
        try await waitUntil("发现流停了，座位交还了", timeoutSeconds: 10) { !sink.scanDesk.isAttached }
        let after = try await scan(sink)
        XCTAssertEqual(after, ReceiverScanOutcome(notScanned: .notSearching))
    }

    // MARK: 找得到

    /// 叫了才找：车机在网段的第一个地址上听着，一遍就报出来，来源标着「探测到的」；答复说试了 253 个、连得上
    /// 1 个（头一个试的就是网段第一个地址）。车机那头只看到一条连接，一个字节都没收到就被关了。只找这一遍，之后不再碰。
    func testAScanFindsACarThatDoesNotAnnounceItself() async throws {
        let rig = Rig()
        rig.joinTheCarsHotspot()
        let car = try BareListener(on: rig.wire, at: Self.car)
        let sink = rig.sink()
        let watch = rig.watch(sink)

        let outcome = try await scan(sink)
        XCTAssertEqual(outcome, ReceiverScanOutcome(tried: 253, found: 1))
        try await watch.expect([.appeared(probed(Self.car))], "探测到车机")
        // 车机那头要读到连接被关了才记下这一条：等它记下。
        try await waitUntil("车机那头看到连接被关了", timeoutSeconds: 10) { await car.visits.count == 1 }
        let seen = await car.visits
        XCTAssertEqual(seen, [0], "只建了一条连接，没发字节")
        XCTAssertEqual(rig.fabric.attempts.count, 253)
        XCTAssertTrue(rig.fabric.attempts.prefix(16).contains(Self.car), "头一批里就有车机多半在的地址")
        XCTAssertEqual(rig.rounds, ["tried= reachable=\(Self.car)"])
        let note = rig.notes.notes(about: "easyconn.probe.round").first
        XCTAssertEqual(note?["local"], "192.168.43.20/24")
        XCTAssertEqual(note?["candidates"], "253")

        rig.clock.advance(by: .seconds(60))
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(rig.fabric.attempts.count, 253, "只找那一遍")
        XCTAssertEqual(rig.clock.pendingDelays, [])
        watch.stop()
    }

    /// 每一遍记下的本机地址：蜂窝、VPN 只记类别和网卡名，不记地址；也不往那块网卡的网段里探。
    func testTheRoundNoteNeverCarriesACarrierAddress() async throws {
        let rig = Rig()
        rig.addresses.set([
            wifi("192.168.43.20"), wifi("10.20.30.40", on: "pdp_ip0"), wifi("10.8.0.2", on: "utun3"),
        ])
        let car = try BareListener(on: rig.wire, at: Self.car)
        let sink = rig.sink()
        let watch = rig.watch(sink)

        _ = try await scan(sink)
        let note = rig.notes.notes(about: "easyconn.probe.round").first
        XCTAssertEqual(note?["local"], "192.168.43.20/24,<cellular> pdp_ip0,<vpn> utun3")
        XCTAssertEqual(note?["candidates"], "253", "只探局域网那一个网段")
        XCTAssertFalse(rig.fabric.attempts.contains { $0.hasPrefix("10.") })
        _ = car
        watch.stop()
    }

    /// 没找到就说没找到（试了 253 个、连得上 0 个），不自己再找；车机后来起来了，用户再点一次才找到。每一遍各记
    /// 一笔。
    func testAScanThatFindsNothingSaysSoAndTheNextOneFindsALateCar() async throws {
        let rig = Rig()
        rig.joinTheCarsHotspot()
        let sink = rig.sink()
        let watch = rig.watch(sink)

        let first = try await scan(sink)
        XCTAssertEqual(first, ReceiverScanOutcome(tried: 253, found: 0))
        XCTAssertEqual(watch.events, [])
        _ = try BareListener(on: rig.wire, at: Self.car)
        rig.clock.advance(by: .seconds(60))
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(watch.events, [], "车机起来了也不自己去找")
        XCTAssertEqual(rig.fabric.attempts.count, 253)

        let second = try await scan(sink)
        XCTAssertEqual(second, ReceiverScanOutcome(tried: 253, found: 1))
        try await watch.expect([.appeared(probed(Self.car))], "再点一次找到了")
        XCTAssertEqual(rig.rounds, ["tried= reachable=", "tried= reachable=\(Self.car)"])
        watch.stop()
    }

    /// 以前连成功过的地址排在前头探（组合根给的那一份）。
    func testRememberedAddressesAreProbedToo() async throws {
        let rig = Rig()
        rig.joinTheCarsHotspot()
        _ = try BareListener(on: rig.wire, at: "192.168.43.77:10930")
        let sink = rig.sink(remembered: ["192.168.43.77:10930", "192.168.9.9:10930"])
        let watch = rig.watch(sink)

        let outcome = try await scan(sink)
        XCTAssertEqual(outcome, ReceiverScanOutcome(tried: 253, found: 1))
        try await watch.expect([.appeared(probed("192.168.43.77:10930"))], "记着的地址上有车机")
        XCTAssertTrue(
            Set(["192.168.43.77:10930", Self.car]).isSubset(of: Set(rig.fabric.attempts.prefix(16))),
            "记着的地址与车机多半在的地址都在头一批里")
        XCTAssertFalse(rig.fabric.attempts.contains("192.168.9.9:10930"), "别的网段的那个没探")
        watch.stop()
    }

    /// 有一个地址既不通也不拒绝：连得上的那台不等它，先报出来；这一批到 1 秒收场，卡着的那次连接被取消。
    func testAReachableCarIsReportedWithoutWaitingForAStalledProbe() async throws {
        let rig = Rig()
        rig.joinTheCarsHotspot()
        _ = try BareListener(on: rig.wire, at: Self.car)
        rig.fabric.stall("192.168.43.77:10930")
        let sink = rig.sink(remembered: ["192.168.43.77:10930"])
        let watch = rig.watch(sink)

        let asking = Task { await sink.scanForReceivers() }
        try await watch.expect([.appeared(probed(Self.car))], "不等卡着的那个")
        try await rig.timers([1], "这一批还在等卡着的那个，到 1 秒为止")
        rig.clock.advance(by: .seconds(1))
        let outcome = try await withTimeout("这一遍收场了", seconds: 10) { await asking.value }
        XCTAssertEqual(outcome, ReceiverScanOutcome(tried: 253, found: 1))
        XCTAssertEqual(rig.fabric.stalledNow, 0, "卡着的那次连接被取消了")
        XCTAssertEqual(rig.rounds, ["tried= reachable=\(Self.car)"])
        XCTAssertEqual(rig.clock.pendingDelays, [])
        watch.stop()
    }

    /// 这个进程里连成功过的地址，之后找的时候也先试（不用组合根给）。
    func testAnEndpointThisProcessConnectedToIsProbedLater() async throws {
        let rig = Rig()
        rig.joinTheCarsHotspot()
        let elsewhere = "192.168.43.77:10930"
        let car = VirtualEasyConnCar(
            inviteEndpoint: TransportEndpoint(elsewhere), pullCount: 1,
            disconnectSettleTime: VirtualEasyConnCar.measuredDisconnectSettleTime)
        car.start(env: RuntimeEnv(clock: rig.clock, random: DeterministicRandom(), fabric: rig.wire))
        let sink = rig.sink()
        let (env, peer) = (rig.env, DiscoveredPeer(id: elsewhere, name: "手填的", sinkID: sink.id))
        let session = try await withTimeout("连上手填地址的车机", seconds: 10) {
            try await sink.connect(to: peer, env: env)
        }
        await session.teardown()

        let watch = rig.watch(sink)
        _ = try await scan(sink)
        try await watch.expect([.appeared(probed(elsewhere))], "连成功过的地址上探测到车机")
        watch.stop()
    }

    /// 连成功过的地址跨启动也记着：上一次运行连成的端点存在键值存储里，这一次运行（另一个宿、同一份存储）
    /// 找的时候先试它——车机不在「多半在的地址」上、广播又迟迟不到的时候靠它。
    func testAnEndpointConnectedInAnEarlierRunIsProbedInTheNext() async throws {
        let rig = Rig()
        rig.joinTheCarsHotspot()
        let elsewhere = "192.168.43.77:10930"
        let store = InMemoryKeyValueStore()
        let car = VirtualEasyConnCar(
            inviteEndpoint: TransportEndpoint(elsewhere), pullCount: 1,
            disconnectSettleTime: VirtualEasyConnCar.measuredDisconnectSettleTime)
        car.start(env: RuntimeEnv(clock: rig.clock, random: DeterministicRandom(), fabric: rig.wire))

        // 上一次运行：连成了。
        let earlier = rig.sink(memory: EasyConnEndpointMemory(store: store))
        let (env, peer) = (rig.env, DiscoveredPeer(id: elsewhere, name: "手填的", sinkID: earlier.id))
        XCTAssertEqual(EasyConnEndpointMemory(store: store).all, [], "还没连成：什么都没记")
        let session = try await withTimeout("连上手填地址的车机", seconds: 10) {
            try await earlier.connect(to: peer, env: env)
        }
        await session.teardown()
        XCTAssertEqual(EasyConnEndpointMemory(store: store).all, [elsewhere], "连成了才记")

        // 这一次运行：一个新的宿（进程里什么都没记），同一份存储。
        let later = rig.sink(memory: EasyConnEndpointMemory(store: store))
        let watch = rig.watch(later)
        _ = try await scan(later)
        try await watch.expect([.appeared(probed(elsewhere))], "上一次连成的地址上探测到车机")
        watch.stop()
    }

    /// 跨启动的那份记忆：最近的在前、至多 3 个、同一个不重复；不是 IPv4 端点的不记；存的东西读不懂就当没有。
    func testTheEndpointMemoryKeepsTheThreeMostRecent() throws {
        let store = InMemoryKeyValueStore()
        let memory = EasyConnEndpointMemory(store: store)
        XCTAssertEqual(memory.all, [])
        for endpoint in ["10.0.0.1:10930", "10.0.0.2:10930", "10.0.0.3:10930", "10.0.0.4:10930"] {
            memory.note(endpoint)
        }
        XCTAssertEqual(memory.all, ["10.0.0.4:10930", "10.0.0.3:10930", "10.0.0.2:10930"])
        memory.note("10.0.0.2:10930")
        XCTAssertEqual(memory.all, ["10.0.0.2:10930", "10.0.0.4:10930", "10.0.0.3:10930"], "又连成的排到最前")
        for odd in ["car.local:10930", "fe80::1:10930", "not an endpoint", ""] { memory.note(odd) }
        XCTAssertEqual(memory.all, ["10.0.0.2:10930", "10.0.0.4:10930", "10.0.0.3:10930"], "不是 IPv4 端点的不记")
        XCTAssertEqual(EasyConnEndpointMemory(store: store).all, memory.all, "换一个对象读同一份存储")

        // 存储里是别的东西：当没有；里面混着不能用的：只留能用的。
        store.set(Data("garbage".utf8), forKey: EasyConnEndpointMemory.key)
        XCTAssertEqual(memory.all, [])
        store.set(
            try JSONEncoder().encode([
                "x", "10.0.0.9:10930", "y", "10.0.0.8:10930", "10.0.0.7:10930", "10.0.0.6:1",
            ]),
            forKey: EasyConnEndpointMemory.key)
        XCTAssertEqual(memory.all, ["10.0.0.9:10930", "10.0.0.8:10930", "10.0.0.7:10930"])
        XCTAssertEqual(EasyConnEndpointMemory.capacity, 3)
    }

    /// 邀请钉网卡的时候（`pinsInviteToPeerSubnet`），探测走的路由和邀请一样：先钉在车机那个网段的网卡上；
    /// 钉的那次当场失败（这里是那个端点没登记网卡），换成不钉的再试，照样探得到。
    func testProbesUseTheSameRoutesAsInvites() async throws {
        let rig = Rig()
        rig.addresses.set([wifi("192.168.43.2", prefix: 30)])
        _ = try BareListener(on: rig.wire, at: Self.car)
        rig.wire.setInterface(.wifi, address: "192.168.43.2", for: TransportEndpoint(Self.car))
        let pinned = rig.sink(pinned: true)
        let watch = rig.watch(pinned)
        _ = try await scan(pinned)
        try await watch.expect([.appeared(probed(Self.car))], "钉着网卡探测到车机")
        XCTAssertEqual(rig.fabric.routes, [.matchingSubnet("192.168.43.1")], "钉住的那次就连上了，没有再试别的")
        watch.stop()

        let other = Rig()
        other.addresses.set([wifi("192.168.43.2", prefix: 30)])
        _ = try BareListener(on: other.wire, at: Self.car)
        other.wire.setInterface(.cellular, address: "10.20.30.40", for: TransportEndpoint(Self.car))
        let unpinned = other.sink(pinned: true)
        let fallback = other.watch(unpinned)
        _ = try await scan(unpinned)
        try await fallback.expect([.appeared(probed(Self.car))], "钉不上，换成不钉的探测到车机")
        XCTAssertEqual(other.fabric.routes, [.matchingSubnet("192.168.43.1"), .any])
        fallback.stop()
    }

    /// 正找着又有人叫：等的是同一遍的结果，不另起一遍（车机那头只多一条连接）。
    func testTwoCallersShareOneRound() async throws {
        let rig = Rig()
        rig.joinTheCarsHotspot()
        _ = try BareListener(on: rig.wire, at: Self.car)
        rig.fabric.stall("192.168.43.77:10930")
        let sink = rig.sink(remembered: ["192.168.43.77:10930"])
        let watch = rig.watch(sink)

        let first = Task { await sink.scanForReceivers() }
        try await rig.timers([1], "头一遍正等着卡着的那个")
        let second = Task { await sink.scanForReceivers() }
        try await Task.sleep(nanoseconds: 30_000_000)
        rig.clock.advance(by: .seconds(1))
        let outcomes = try await withTimeout("两个都答了", seconds: 10) {
            [await first.value, await second.value]
        }
        XCTAssertEqual(outcomes, Array(repeating: ReceiverScanOutcome(tried: 253, found: 1), count: 2))
        XCTAssertEqual(rig.rounds.count, 1, "只找了一遍")
        XCTAssertEqual(rig.fabric.attempts.count, 253)
        watch.stop()
    }

    // MARK: 只试多半在的那几个

    /// 只试车机多半在的那几个地址的那一遍（`.likely`；蓝牙起的那一次投屏连上了车机的网、浏览却迟迟不报时，
    /// 控制器自己叫的）：试的只是以前连成功过、还在这个网段里的，和网段的第一个地址——网段里别的地址一个不碰。
    /// 连得上的照常报成一台没有身份的车机；只建连接、不发字节。记的那一笔写着范围、试了哪几个。
    func testTheLikelyReachOnlyTriesWhereTheCarShouldBe() async throws {
        let rig = Rig()
        rig.joinTheCarsHotspot()
        let car = try BareListener(on: rig.wire, at: Self.car)
        let sink = rig.sink(remembered: ["192.168.43.77:10930", "10.0.0.9:10930"])
        let watch = rig.watch(sink)

        let outcome = try await withTimeout("试完一遍", seconds: 10) {
            await sink.scanForReceivers(.likely) { _ in }
        }
        XCTAssertEqual(outcome, ReceiverScanOutcome(tried: 2, found: 1))
        try await watch.expect([.appeared(probed(Self.car))], "试连到车机")
        try await waitUntil("车机那头看到连接被关了", timeoutSeconds: 10) { await car.visits.count == 1 }
        let seen = await car.visits
        XCTAssertEqual(seen, [0], "只建了一条连接，没发字节")
        XCTAssertEqual(
            Set(rig.fabric.attempts), ["192.168.43.77:10930", Self.car],
            "只这两个：记着的里还在这个网段的那一个，和网段的第一个地址")
        XCTAssertEqual(rig.reaches, ["likely 2"])
        XCTAssertEqual(rig.rounds, ["tried=192.168.43.77:10930,\(Self.car) reachable=\(Self.car)"])
        XCTAssertEqual(rig.clock.pendingDelays, [])
        watch.stop()
    }

    /// 那几个地址一个都连不上：答试了几个、连得上 0 个，不接着去扫整个网段。正试着这一遍、又有人叫找整个网段
    /// 的：不接（一次只探一遍），那一头自己记没去找。
    func testTheLikelyReachDoesNotGoOnToTheWholeNetwork() async throws {
        let rig = Rig()
        rig.joinTheCarsHotspot()
        let sink = rig.sink()
        let watch = rig.watch(sink)
        let nothing = try await withTimeout("试完一遍", seconds: 10) {
            await sink.scanForReceivers(.likely) { _ in }
        }
        XCTAssertEqual(nothing, ReceiverScanOutcome(tried: 1, found: 0))
        XCTAssertEqual(rig.fabric.attempts, [Self.car], "只试了网段的第一个地址")

        rig.fabric.stall(Self.car)
        let likely = Task { await sink.scanForReceivers(.likely) { _ in } }
        try await rig.timers([1], "这一遍正等着卡着的那个")
        let whole = try await withTimeout("另一种范围的当场有答复", seconds: 10) {
            await sink.scanForReceivers(.wholeNetwork) { _ in }
        }
        XCTAssertEqual(whole, ReceiverScanOutcome(notScanned: .busy))
        rig.clock.advance(by: .seconds(1))
        let stalled = try await withTimeout("卡着的那一遍到点收场", seconds: 10) { await likely.value }
        XCTAssertEqual(stalled, ReceiverScanOutcome(tried: 1, found: 0))
        XCTAssertEqual(rig.fabric.attempts, [Self.car, Self.car], "前后两遍各只试了那一个地址")
        XCTAssertEqual(rig.reaches, ["likely 1", "likely 1"])
        watch.stop()
    }

    // MARK: 整个网段

    /// 没人叫就不扫整个网段；叫了之后 253 个地址各试一下，车机当场报出来，进度一批一批报（16 个一批），
    /// 车机那头只有一条连接、一个字节都没收到。探的都在手机的那个 /24 里，没有本机自己。
    func testTheWholeNetworkIsOnlySweptWhenAskedAndFindsACarAnywhereInIt() async throws {
        let rig = Rig()
        rig.joinTheCarsHotspot()
        let elsewhere = "192.168.43.57:10930"
        let car = try BareListener(on: rig.wire, at: elsewhere)
        let sink = rig.sink()
        let watch = rig.watch(sink)

        rig.clock.advance(by: .seconds(120))
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(rig.fabric.attempts, [], "没人叫不自己扫整个网段")
        XCTAssertEqual(watch.events, [])

        let (asking, progress) = sweep(sink)
        let outcome = try await withTimeout("整个网段找完了", seconds: 20) { await asking.value }
        XCTAssertEqual(outcome, ReceiverScanOutcome(tried: 253, found: 1))
        try await watch.expect([.appeared(probed(elsewhere))], "车机报出来了")
        let swept = rig.fabric.attempts
        XCTAssertEqual(swept.count, 253)
        XCTAssertEqual(Set(swept), Set((1...254).filter { $0 != 20 }.map { "192.168.43.\($0):10930" }))
        // 16 个一批报一次；连上车机的那一下（它在第 4 批里）另报一次，不等那一批完。
        XCTAssertEqual(
            progress.all.map(\.tried), [0, 16, 32, 48, 48] + stride(from: 64, through: 240, by: 16) + [253])
        XCTAssertEqual(
            progress.all.map(\.found), Array(repeating: 0, count: 4) + Array(repeating: 1, count: 14))
        XCTAssertEqual(Set(progress.all.map(\.total)), [253])
        XCTAssertEqual(progress.all.last, ReceiverScanProgress(tried: 253, total: 253, found: 1))
        try await waitUntil("车机那头看到连接被关了", timeoutSeconds: 10) { await car.visits.count == 1 }
        let seen = await car.visits
        XCTAssertEqual(seen, [0], "只建了一条连接，没发字节")
        XCTAssertEqual(rig.reaches, ["wholeNetwork 253"])
        let note = rig.notes.notes(about: "easyconn.probe.round").last
        XCTAssertEqual(note?["tried"], "", "两百多个地址不逐个列")
        XCTAssertEqual(note?["reachable"], elsewhere)
        XCTAssertEqual(rig.clock.pendingDelays, [])
        watch.stop()
    }

    /// 整个网段那一遍一批 16 个、一批至多等 1 秒、上一批完了才起下一批：任何时刻挂着的连接不超过 16 条。
    /// 这里每个地址都既不通也不拒绝（最慢的情形）：253 个地址 16 批，正好 16 秒。
    func testTheWholeNetworkSweepNeverHasMoreThanSixteenConnectionsPending() async throws {
        let rig = Rig()
        rig.joinTheCarsHotspot()
        rig.fabric.stallEverything()
        let sink = rig.sink()
        let watch = rig.watch(sink)
        let fabric = rig.fabric

        let (asking, progress) = sweep(sink)
        for batch in 1...16 {
            let size = batch < 16 ? 16 : 13
            let begun = (batch - 1) * 16 + size
            try await waitUntil("第 \(batch) 批起了", timeoutSeconds: 10) {
                fabric.attempts.count == begun && fabric.stalledNow == size
            }
            try await rig.timers([1], "第 \(batch) 批至多等 1 秒")
            XCTAssertLessThanOrEqual(fabric.mostStalledAtOnce, 16)
            // 上一批的进度是另一个任务转过来的，这一批起了它不一定已经到：等它到，不当场看。
            let reported = (batch - 1) * 16
            try await waitUntil("报到了 \(reported) 个", timeoutSeconds: 10) {
                progress.all.last?.tried == reported
            }
            XCTAssertEqual(fabric.attempts.count, begun, "这一批没完，下一批不起")
            rig.clock.advance(by: .seconds(1))
        }
        let outcome = try await withTimeout("整个网段找完了", seconds: 10) { await asking.value }
        XCTAssertEqual(outcome, ReceiverScanOutcome(tried: 253, found: 0))
        XCTAssertEqual(rig.clock.now().nanos, TimeSpan.seconds(16).nanos, "最慢 16 秒")
        XCTAssertEqual(fabric.mostStalledAtOnce, 16)
        XCTAssertEqual(fabric.attempts.count, 253)
        try await rig.timers([], "时钟上不留定时器")
        watch.stop()
    }

    /// 整个网段找到一半，叫的那一头不要了（用户点了「停止扫描」、退到后台、开投了）：当场停，卡着的连接取消，
    /// 后面的批不起，时钟上不留定时器；已经报出来的那一台不撤。
    func testAWholeNetworkSweepStopsAtOnceWhenTheCallerCancels() async throws {
        let rig = Rig()
        rig.joinTheCarsHotspot()
        let early = "192.168.43.5:10930"
        _ = try BareListener(on: rig.wire, at: early)
        rig.fabric.stallEverything(except: [early])
        let sink = rig.sink()
        let watch = rig.watch(sink)
        let fabric = rig.fabric

        let (asking, progress) = sweep(sink)
        try await watch.expect([.appeared(probed(early))], "头一批里的那一台当场报了")
        // 等头一批的 16 条都发起了再拨钟：到点的那只闹钟先挂上、连接后发起的话，没发起的那几条到点就不发了。
        try await waitUntil("头一批 16 条都发起了", timeoutSeconds: 10) {
            fabric.attempts.count == 16 && fabric.stalledNow == 15
        }
        try await rig.timers([1], "头一批还在等")
        rig.clock.advance(by: .seconds(1))
        try await waitUntil("第二批起了", timeoutSeconds: 10) {
            fabric.attempts.count == 32 && fabric.stalledNow == 16
        }
        try await rig.timers([1], "第二批在等")
        try await waitUntil("头一批的进度报了", timeoutSeconds: 10) { progress.all.count == 3 }
        asking.cancel()
        let outcome = try await withTimeout("当场答了", seconds: 10) { await asking.value }
        XCTAssertEqual(outcome.notScanned, .cancelled)
        try await rig.timers([], "停了：时钟上不留定时器")
        try await waitUntil("卡着的连接都取消了", timeoutSeconds: 10) { fabric.stalledNow == 0 }
        rig.clock.advance(by: .seconds(30))
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(fabric.attempts.count, 32, "后面的批没起")
        XCTAssertEqual(
            progress.all,
            [(0, 0), (0, 1), (16, 1)].map { ReceiverScanProgress(tried: $0.0, total: 253, found: $0.1) })
        XCTAssertEqual(watch.events, [.appeared(probed(early))], "报出来的那一台不撤")
        XCTAssertEqual(rig.reaches, [], "没找完的那一遍不记")
        watch.stop()
    }

    /// 整个网段找到一半浏览到车机了：停下，答「已经找到了」，带着到那时探了几个；发现流停了：答「不要了」。
    func testAWholeNetworkSweepEndsWhenACarIsAnnouncedOrTheSearchStops() async throws {
        let rig = Rig()
        rig.joinTheCarsHotspot()
        rig.fabric.stallEverything()
        let sink = rig.sink()
        let watch = rig.watch(sink)
        let fabric = rig.fabric

        let (asking, progress) = sweep(sink)
        try await waitUntil("头一批 16 条都发起了", timeoutSeconds: 10) {
            fabric.attempts.count == 16 && fabric.stalledNow == 16
        }
        try await rig.timers([1], "头一批在等")
        rig.clock.advance(by: .seconds(1))
        try await waitUntil("第二批起了", timeoutSeconds: 10) { fabric.attempts.count == 32 }
        try await waitUntil("头一批的进度报了", timeoutSeconds: 10) { progress.all.last?.tried == 16 }
        rig.announce(at: "192.168.43.50")
        let outcome = try await withTimeout("答了", seconds: 10) { await asking.value }
        XCTAssertEqual(outcome, ReceiverScanOutcome(tried: 16, found: 0, notScanned: .alreadyFound))
        try await rig.timers([], "停了")
        watch.stop()

        let other = Rig()
        other.joinTheCarsHotspot()
        other.fabric.stallEverything()
        let stopping = other.sink()
        let search = other.watch(stopping)
        let (second, _) = sweep(stopping)
        try await other.timers([1], "头一批在等")
        search.stop()
        let ended = try await withTimeout("答了", seconds: 10) { await second.value }
        XCTAssertEqual(ended.notScanned, .cancelled)
        try await other.timers([], "时钟上不留定时器")
    }

    /// 正找着整个网段又有人叫：不另起一遍，等同一遍的结果，并立即拿到此刻的进度。
    func testASecondCallerJoinsARunningSweepAndGetsCurrentProgress() async throws {
        let rig = Rig()
        rig.joinTheCarsHotspot()
        rig.fabric.stallEverything()
        let sink = rig.sink()
        let watch = rig.watch(sink)

        let (asking, _) = sweep(sink)
        let fabric = rig.fabric
        try await waitUntil("头一批 16 条都发起了", timeoutSeconds: 10) {
            fabric.attempts.count == 16 && fabric.stalledNow == 16
        }
        try await rig.timers([1], "头一批在等")
        let (joined, joinedProgress) = sweep(sink)
        try await waitUntil("后来的那一位拿到了此刻的进度", timeoutSeconds: 10) { joinedProgress.all.count == 1 }
        XCTAssertEqual(joinedProgress.all, [ReceiverScanProgress(tried: 0, total: 253, found: 0)])
        XCTAssertEqual(rig.fabric.attempts.count, 16, "没有另起一遍")
        asking.cancel()
        joined.cancel()
        _ = try await withTimeout("都答了", seconds: 10) { [await asking.value, await joined.value] }
        try await rig.timers([], "都不要了：停了")
        watch.stop()
    }

    /// 手机只有蜂窝和 VPN：整个网段那一遍一个地址都不探。手机自己开着个人热点（/28）：扫其余 13 个地址。
    func testTheWholeNetworkSweepTouchesNothingOffTheLocalNetwork() async throws {
        let rig = Rig()
        rig.addresses.set([wifi("10.20.30.40", on: "pdp_ip0"), wifi("10.8.0.2", on: "utun3")])
        let sink = rig.sink()
        let watch = rig.watch(sink)
        let (asking, progress) = sweep(sink)
        let outcome = try await withTimeout("答了", seconds: 10) { await asking.value }
        XCTAssertEqual(outcome, ReceiverScanOutcome(tried: 0, found: 0))
        XCTAssertEqual(progress.all, [ReceiverScanProgress(tried: 0, total: 0, found: 0)])
        XCTAssertEqual(rig.fabric.attempts, [])

        rig.addresses.set([wifi("172.20.10.1", prefix: 28, on: "bridge100")])
        let hotspot = try await scan(sink)
        XCTAssertEqual(hotspot, ReceiverScanOutcome(tried: 13, found: 0))
        watch.stop()
    }

    // MARK: 停得下来

    /// 叫的那一头不要了（任务被取消：用户点了停止、退到后台、开投了）：当场答「不要了」，卡着的连接取消，时钟上
    /// 不留定时器；已经报出来的那一台不撤。
    func testCancellingTheCallerStopsTheScanAtOnce() async throws {
        let rig = Rig()
        rig.joinTheCarsHotspot()
        _ = try BareListener(on: rig.wire, at: Self.car)
        rig.fabric.stall("192.168.43.77:10930")
        let sink = rig.sink(remembered: ["192.168.43.77:10930"])
        let watch = rig.watch(sink)

        let asking = Task { await sink.scanForReceivers() }
        try await watch.expect([.appeared(probed(Self.car))], "先报了连得上的那一台")
        try await rig.timers([1], "还在等卡着的那个")
        asking.cancel()
        let outcome = try await withTimeout("当场答了", seconds: 10) { await asking.value }
        XCTAssertEqual(outcome, ReceiverScanOutcome(notScanned: .cancelled))
        try await rig.timers([], "那一遍停了：时钟上不留定时器")
        let fabric = rig.fabric
        try await waitUntil("卡着的那次连接被取消了", timeoutSeconds: 10) { fabric.stalledNow == 0 }
        XCTAssertEqual(rig.rounds, [], "没找完的那一遍不记")
        XCTAssertEqual(watch.events, [.appeared(probed(Self.car))])

        // 之后再叫照常找。
        rig.fabric.unstall("192.168.43.77:10930")
        let again = try await scan(sink)
        XCTAssertEqual(again, ReceiverScanOutcome(tried: 253, found: 1))
        watch.stop()
    }

    /// 发现流停了（不再找车机了）：正找着的那一遍答「不要了」，卡着的连接取消，时钟上不留定时器。
    func testStoppingTheSubscriptionStopsTheScan() async throws {
        let rig = Rig()
        rig.joinTheCarsHotspot()
        rig.fabric.stall(Self.car)
        let sink = rig.sink()
        let watch = rig.watch(sink)
        let asking = Task { await sink.scanForReceivers() }
        try await rig.timers([1], "正等着卡着的那个")
        watch.stop()
        let outcome = try await withTimeout("答了", seconds: 10) { await asking.value }
        XCTAssertEqual(outcome, ReceiverScanOutcome(notScanned: .cancelled))
        try await rig.timers([], "时钟上不留定时器")
        let fabric = rig.fabric
        try await waitUntil("卡着的那次连接被取消了", timeoutSeconds: 10) { fabric.stalledNow == 0 }
    }

    /// 没有本地网络权限：浏览以这个原因结束，这条流也跟着以它结束；之后再叫答「没在找」。
    func testWithoutLocalNetworkPermissionTheStreamEndsWithThatReason() async throws {
        let rig = Rig()
        rig.joinTheCarsHotspot()
        let sink = rig.sink()
        let watch = rig.watch(sink)
        rig.directory.denyPermission()
        let ended = try await withTimeout("流结束", seconds: 10) { await watch.ending() }
        XCTAssertEqual(ended as? ServiceDiscoveryError, .permissionDenied)
        try await waitUntil("座位交还了", timeoutSeconds: 10) { !sink.scanDesk.isAttached }
        let outcome = try await scan(sink)
        XCTAssertEqual(outcome, ReceiverScanOutcome(notScanned: .notSearching))
        XCTAssertEqual(rig.fabric.attempts, [])
    }

    // MARK: 和浏览到的合在一起

    /// 探测到的车机不听了：再找两遍都连不上才报下线（一遍没连上可能只是那一下没连上）。
    func testAProbedCarIsReportedGoneAfterTwoFailedScans() async throws {
        let rig = Rig()
        rig.joinTheCarsHotspot()
        let car = try BareListener(on: rig.wire, at: Self.car)
        let sink = rig.sink()
        let watch = rig.watch(sink)
        _ = try await scan(sink)
        try await watch.expect([.appeared(probed(Self.car))], "探测到车机")

        await car.close()
        let once = try await scan(sink)
        XCTAssertEqual(once, ReceiverScanOutcome(tried: 253, found: 0))
        XCTAssertEqual(watch.events.count, 1, "一遍没连上：先留着")
        _ = try await scan(sink)
        try await watch.expect(
            [.appeared(probed(Self.car)), .disappeared(id: Self.car)], "连着两遍连不上：下线")
        watch.stop()
    }

    /// 浏览到的车机和探测到的是同一个地址：浏览到的接手那一行（名字、身份都有了）。已经浏览到车机了再叫：
    /// 用不着找，答「已经找到了」，不碰网络。
    func testAnAnnouncedCarAtTheSameAddressTakesOverAndScanningIsNoLongerNeeded() async throws {
        let rig = Rig()
        rig.joinTheCarsHotspot()
        _ = try BareListener(on: rig.wire, at: Self.car)
        let sink = rig.sink()
        let watch = rig.watch(sink)
        _ = try await scan(sink)
        try await watch.expect([.appeared(probed(Self.car))], "探测到车机")

        rig.announce(at: "192.168.43.1")
        let announced = DiscoveredPeer(
            id: Self.car, name: "车机甲", sinkID: SinkID("easyconn.reverse"), identity: "HU-0001")
        try await watch.expect([.appeared(probed(Self.car)), .updated(announced)], "浏览到的接手")
        let before = rig.fabric.attempts.count
        let outcome = try await scan(sink)
        XCTAssertEqual(outcome, ReceiverScanOutcome(notScanned: .alreadyFound))
        XCTAssertEqual(rig.fabric.attempts.count, before, "没去连")
        watch.stop()
    }

    /// 浏览到的车机在另一个地址上：它上线，探测到的那台撤掉。
    func testAnAnnouncedCarElsewhereRetiresTheProbedOne() async throws {
        let rig = Rig()
        rig.joinTheCarsHotspot()
        _ = try BareListener(on: rig.wire, at: Self.car)
        let sink = rig.sink()
        let watch = rig.watch(sink)
        _ = try await scan(sink)
        try await watch.expect([.appeared(probed(Self.car))], "探测到车机")

        rig.announce(at: "192.168.43.50")
        let announced = DiscoveredPeer(
            id: "192.168.43.50:10930", name: "车机甲", sinkID: SinkID("easyconn.reverse"), identity: "HU-0001")
        try await watch.expect(
            [.appeared(probed(Self.car)), .appeared(announced), .disappeared(id: Self.car)],
            "浏览到的上线，探测到的撤掉")
        watch.stop()
    }

    /// 正找着的时候浏览到车机了：那一遍停下，答「已经找到了」。
    func testAnAnnouncementDuringAScanEndsIt() async throws {
        let rig = Rig()
        rig.joinTheCarsHotspot()
        rig.fabric.stall(Self.car)
        let sink = rig.sink()
        let watch = rig.watch(sink)
        let asking = Task { await sink.scanForReceivers() }
        try await rig.timers([1], "正等着卡着的那个")
        rig.announce(at: "192.168.43.50")
        let outcome = try await withTimeout("答了", seconds: 10) { await asking.value }
        XCTAssertEqual(outcome, ReceiverScanOutcome(notScanned: .alreadyFound))
        try await rig.timers([], "那一遍停了")
        watch.stop()
    }

    /// 找到的那一刻记一笔；它的广播后来才到，再记一笔，写明之前是探测到的——两笔之间就是「口早就开着、广播
    /// 晚到了多久」。
    func testWhenACarIsFoundIsNotedForTheScanAndForItsAnnouncement() async throws {
        let rig = Rig()
        rig.addresses.set([wifi("172.20.10.1", prefix: 28, on: "bridge100")])
        let car = "172.20.10.10:10930"
        _ = try BareListener(on: rig.wire, at: car)
        let sink = rig.sink()
        let watch = rig.watch(sink)
        XCTAssertEqual(rig.notes.notes(about: "easyconn.discovery.heard").count, 0)

        rig.clock.advance(by: .seconds(2))
        let outcome = try await scan(sink)
        XCTAssertEqual(outcome, ReceiverScanOutcome(tried: 13, found: 1), "手机自己开着热点：别的 13 个地址逐个试")
        try await watch.expect([.appeared(probed(car))], "找到了")
        rig.clock.advance(by: .seconds(50))
        rig.announce(at: "172.20.10.10")
        let announced = DiscoveredPeer(
            id: car, name: "车机甲", sinkID: SinkID("easyconn.reverse"), identity: "HU-0001")
        try await watch.expect([.appeared(probed(car)), .updated(announced)], "广播到了，浏览到的接手")

        let heard = rig.notes.notes(about: "easyconn.discovery.heard").map { note in
            note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
        }
        XCTAssertEqual(
            heard,
            [
                "peer=172.20.10.10:10930 origin=probed afterMs=2000 before=-",
                "peer=172.20.10.10:10930 origin=announced afterMs=52000 before=probed",
            ])
        watch.stop()
    }

    // MARK: 换了网络

    /// 本机地址表变了（换了网络）：找到的那几台是上一个网络里的，当场撤掉；不自己去新的网络里找。
    func testAChangeOfLocalAddressesDropsWhatWasFound() async throws {
        let rig = Rig()
        rig.joinTheCarsHotspot()
        _ = try BareListener(on: rig.wire, at: Self.car)
        let sink = rig.sink()
        let watch = rig.watch(sink)
        _ = try await scan(sink)
        try await watch.expect([.appeared(probed(Self.car))], "探测到车机")
        let before = rig.fabric.attempts.count

        rig.addresses.set([wifi("192.168.1.23")])
        rig.connectivity.set(.up)
        try await watch.expect(
            [.appeared(probed(Self.car)), .disappeared(id: Self.car)], "换了网络：撤掉")
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(rig.fabric.attempts.count, before, "不自己去新的网络里找")
        watch.stop()
    }

    /// 网络有动静、地址表没变：什么都不发生。
    func testAConnectivityEventWithoutAnAddressChangeChangesNothing() async throws {
        let rig = Rig()
        rig.joinTheCarsHotspot()
        _ = try BareListener(on: rig.wire, at: Self.car)
        let sink = rig.sink()
        let watch = rig.watch(sink)
        _ = try await scan(sink)
        try await watch.expect([.appeared(probed(Self.car))], "探测到车机")
        rig.connectivity.set(.up)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(watch.events.count, 1)
        XCTAssertEqual(rig.fabric.attempts.count, 253)
        watch.stop()
    }

    /// 地址表变了、没有通知来：下一次叫的时候看出来，上一个网络里找到的先撤掉，再在新的网络里找。
    func testAnAddressChangeWithoutANotificationIsNoticedOnTheNextScan() async throws {
        let rig = Rig()
        rig.joinTheCarsHotspot()
        _ = try BareListener(on: rig.wire, at: Self.car)
        let sink = rig.sink()
        let watch = rig.watch(sink)
        _ = try await scan(sink)
        try await watch.expect([.appeared(probed(Self.car))], "探测到车机")

        rig.addresses.set([wifi("192.168.1.23")])
        let outcome = try await scan(sink)
        XCTAssertEqual(outcome, ReceiverScanOutcome(tried: 253, found: 0))
        try await watch.expect(
            [.appeared(probed(Self.car)), .disappeared(id: Self.car)], "上一个网络里的撤掉")
        let nextAttempts = Array(rig.fabric.attempts.suffix(253))
        XCTAssertTrue(nextAttempts.allSatisfy { $0.hasPrefix("192.168.1.") }, "找的是新的网段")
        XCTAssertTrue(nextAttempts.prefix(16).contains("192.168.1.1:10930"), "新网段多半在的地址在头一批里")
        watch.stop()
    }

    // MARK: 这个宿连着的时候

    /// 这个宿正在连车机、或者连着的时候不找：答「正忙」，一条连接都不发起（对正在投屏的车机再建连接会怎样
    /// 没有实测）；已经列出来的那一行不因此被撤。会话收尾之后照常找。
    func testNothingIsProbedWhileTheSinkIsConnectingOrConnected() async throws {
        let rig = Rig()
        rig.joinTheCarsHotspot()
        // 车机照真车的规矩处理邀请口上的连接：没发邀请就关掉的那种（探测）不算数，之后的邀请照常执行。
        let car = VirtualEasyConnCar(
            inviteEndpoint: TransportEndpoint(Self.car), pullCount: 1,
            disconnectSettleTime: VirtualEasyConnCar.measuredDisconnectSettleTime)
        car.start(env: RuntimeEnv(clock: rig.clock, random: DeterministicRandom(), fabric: rig.wire))
        let sink = rig.sink()
        let watch = rig.watch(sink)
        _ = try await scan(sink)
        try await watch.expect([.appeared(probed(Self.car))], "探测到车机")

        let (env, peer) = (rig.env, probed(Self.car))
        let session = try await withTimeout("连上探测到的车机", seconds: 10) {
            try await sink.connect(to: peer, env: env)
        }
        let before = rig.fabric.attempts.count
        let busy = try await scan(sink)
        XCTAssertEqual(busy, ReceiverScanOutcome(notScanned: .busy))
        XCTAssertEqual(rig.fabric.attempts.count, before, "连着的时候没有再去连邀请口")
        XCTAssertEqual(watch.events.count, 1, "那一行也没有因为不找而被报下线")

        await session.teardown()
        let after = try await scan(sink)
        XCTAssertEqual(after.notScanned, nil, "会话收尾之后照常找")
        XCTAssertEqual(rig.fabric.attempts.count, before + 253)
        XCTAssertEqual(watch.events.count, 1, "车机还在，那一行一直在")
        watch.stop()
    }
}

// MARK: - 用例的构件

/// 一个只在邀请口上听着的监听口：来一条连接就读到对方关掉为止，记下收到了几个字节。
private final class BareListener: @unchecked Sendable {
    private let listener: any TransportListener
    private let seen = VisitLog()

    init(on fabric: InMemoryFabric, at endpoint: String) throws {
        listener = try fabric.listen(on: TransportEndpoint(endpoint))
        let (connections, seen) = (listener.connections, self.seen)
        Task {
            for await transport in connections {
                var bytes = 0
                for await chunk in transport.incoming { bytes += chunk.count }
                await seen.add(bytes)
            }
        }
    }

    /// 来过的每条连接各收到了几个字节（对方关掉之后才记）。
    var visits: [Int] { get async { await seen.all } }

    func close() async { await listener.close() }
}

private actor VisitLog {
    private(set) var all: [Int] = []
    func add(_ bytes: Int) { all.append(bytes) }
}

/// 持续发现的一条订阅：把事件收下来，可以等「到现在为止正好是这些」。
private final class Watch: @unchecked Sendable {
    private let lock = NSLock()
    private var received: [PeerEvent] = []
    private var end: Result<Void, any Error>?
    private var task: Task<Void, Never>?

    init(_ stream: AsyncThrowingStream<PeerEvent, any Error>) {
        task = Task { [weak self] in
            do {
                for try await event in stream { self?.lock.withLock { self?.received.append(event) } }
                self?.lock.withLock { self?.end = .success(()) }
            } catch {
                self?.lock.withLock { self?.end = .failure(error) }
            }
        }
    }

    var events: [PeerEvent] { lock.withLock { received } }

    func expect(_ expected: [PeerEvent], _ what: String) async throws {
        try await waitUntil(what, timeoutSeconds: 10) { self.events == expected }
    }

    /// 流结束时带的错误；正常结束是 nil。
    func ending() async -> (any Error)? {
        while true {
            if let end = lock.withLock({ self.end }) {
                if case .failure(let error) = end { return error }
                return nil
            }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    func stop() { task?.cancel() }
}

/// 整个网段那一遍报来的进度，按先后。
private final class Reports: @unchecked Sendable {
    private let lock = NSLock()
    private var received: [ReceiverScanProgress] = []

    func add(_ progress: ReceiverScanProgress) { lock.withLock { received.append(progress) } }
    var all: [ReceiverScanProgress] { lock.withLock { received } }
}

/// 包在内存网络外面的一层，给宿用：记下每次连出去连的是哪个端点；可以让某个端点上的连接卡住
/// （既不成功也不失败），直到发起它的任务被取消。
private final class ProbedFabric: TransportFabric, @unchecked Sendable {
    private let inner: InMemoryFabric
    private let lock = NSLock()
    private var connects: [String] = []
    private var routesUsed: [RouteHint] = []
    private var stalledEndpoints: Set<String> = []
    private var stallsAllBut: Set<String>?
    private var stalled = 0
    private var mostStalled = 0

    init(_ inner: InMemoryFabric) { self.inner = inner }

    /// 依次连过的端点。
    var attempts: [String] { lock.withLock { connects } }
    /// 依次用过的路由。
    var routes: [RouteHint] { lock.withLock { routesUsed } }
    /// 此刻卡着的连接数。
    var stalledNow: Int { lock.withLock { stalled } }

    /// 同一时刻卡着的连接最多有过几条。
    var mostStalledAtOnce: Int { lock.withLock { mostStalled } }

    func stall(_ endpoint: String) { lock.withLock { _ = stalledEndpoints.insert(endpoint) } }
    /// 每个端点上的连接都卡住（`except` 里的照常）。
    func stallEverything(except: Set<String> = []) { lock.withLock { stallsAllBut = except } }
    func unstall(_ endpoint: String) { lock.withLock { _ = stalledEndpoints.remove(endpoint) } }

    func listen(on endpoint: TransportEndpoint) throws -> any TransportListener {
        try inner.listen(on: endpoint)
    }

    func connect(to endpoint: TransportEndpoint) async throws -> any Transport {
        try await connect(to: endpoint, route: .any)
    }

    func connect(to endpoint: TransportEndpoint, route: RouteHint) async throws -> any Transport {
        let stalls = lock.withLock { () -> Bool in
            connects.append(endpoint.id)
            routesUsed.append(route)
            let stalls =
                stallsAllBut.map { !$0.contains(endpoint.id) } ?? stalledEndpoints.contains(endpoint.id)
            guard stalls else { return false }
            stalled += 1
            mostStalled = max(mostStalled, stalled)
            return true
        }
        if stalls {
            defer { lock.withLock { stalled -= 1 } }
            while !Task.isCancelled { try? await Task.sleep(nanoseconds: 2_000_000) }
            throw CancellationError()
        }
        return try await inner.connect(to: endpoint, route: route)
    }
}
