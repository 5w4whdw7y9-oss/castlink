import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CastLinkCore

/// 按来源地址收连接：共用的那道门（`PeerAdmissionGate`）和现成的几道判断（`PeerAdmissions`）。
/// CarPlay 接收端的四个口、浏览器接收端的监听口用的都是它们。
final class PeerAdmissionTests: XCTestCase {
    /// 对端地址报成 `address` 的一条连接。
    private func connection(from address: String?) -> any Transport {
        InMemoryTransport.pair(bSeesPeerAt: address).1
    }

    private func fields(_ note: DiagnosticNote) -> [String] {
        note.fields.map { "\($0.name)=\($0.value)" }
    }

    private func gate(_ admission: PeerAdmission?, _ notes: RecordingNotes) -> PeerAdmissionGate {
        PeerAdmissionGate(topic: "some.listener.rejected", admission: admission, notes: notes)
    }

    private func addresses(_ list: [(String, String, Int)]) -> VirtualLocalAddresses {
        VirtualLocalAddresses(
            list.map { LocalAddress(interfaceName: $0.0, address: $0.1, prefixLength: $0.2) })
    }

    // MARK: 门

    /// 没给判断：都收，不问、不记。
    func testWithoutAnAdmissionEverythingIsAdmittedAndNothingIsNoted() {
        let notes = RecordingNotes()
        let gate = gate(nil, notes)
        for address in ["127.0.0.1", "192.168.43.77", nil] {
            XCTAssertTrue(gate.admits(connection(from: address), on: "control"))
        }
        XCTAssertTrue(notes.notes.isEmpty)
        XCTAssertTrue(gate.rejectedCounts.isEmpty)
    }

    /// 给了判断：照它说的办。收的不记；不收的记一笔——哪个口、从哪儿来、这个口上第几条——记在给的主题下。
    func testTheAdmissionDecidesAndRejectionsAreNoted() {
        let notes = RecordingNotes()
        let gate = gate({ $0 == "127.0.0.1" }, notes)

        XCTAssertTrue(gate.admits(connection(from: "127.0.0.1"), on: "control"))
        XCTAssertTrue(notes.notes.isEmpty, "收下的不记")

        XCTAssertFalse(gate.admits(connection(from: "192.168.43.77"), on: "media"))
        XCTAssertFalse(gate.admits(connection(from: nil), on: "media"))
        XCTAssertFalse(gate.admits(connection(from: "192.168.43.78"), on: "event"))
        XCTAssertEqual(
            notes.notes(about: "some.listener.rejected").map(fields),
            [
                ["port=media", "from=192.168.43.77", "n=1"],
                ["port=media", "from=unknown", "n=2"],
                ["port=event", "from=192.168.43.78", "n=1"],
            ])
        XCTAssertEqual(notes.notes.count, 3, "只记这一个主题")
        XCTAssertEqual(gate.rejectedCounts, ["media": 2, "event": 1])
    }

    /// 交给判断的地址是规整过的：映射成 IPv6 的 IPv4 写回 IPv4、作用域去掉、小写。记下来的也是这个写法。
    func testTheAdmissionSeesTheNormalizedAddress() {
        let seen = Seen()
        let notes = RecordingNotes()
        let gate = gate(
            {
                seen.add($0)
                return false
            }, notes)
        for address in ["::FFFF:192.168.43.5", "FE80::1%en0", "10.0.0.9", nil] {
            _ = gate.admits(connection(from: address), on: "control")
        }
        XCTAssertEqual(seen.all, ["192.168.43.5", "fe80::1", "10.0.0.9", nil])
        XCTAssertEqual(
            notes.notes.map { $0.fields[1].value }, ["192.168.43.5", "fe80::1", "10.0.0.9", "unknown"])
    }

    /// 反复来连的：每个口头 8 条逐条记，之后每满 100 条记一笔；各口各数各的。数是一条不落的。
    func testAFloodIsCountedInFullButNotedSparingly() {
        let notes = RecordingNotes()
        let gate = gate({ _ in false }, notes)
        for _ in 0..<250 { _ = gate.admits(connection(from: "192.168.43.77"), on: "control") }
        for _ in 0..<9 { _ = gate.admits(connection(from: "192.168.43.77"), on: "media") }

        let noted = notes.notes(about: "some.listener.rejected").map(fields)
        XCTAssertEqual(
            noted.filter { $0[0] == "port=control" }.map { $0[2] },
            (1...8).map { "n=\($0)" } + ["n=100", "n=200"])
        XCTAssertEqual(noted.filter { $0[0] == "port=media" }.map { $0[2] }, (1...8).map { "n=\($0)" })
        XCTAssertEqual(gate.rejectedCounts, ["control": 250, "media": 9])
        XCTAssertEqual(PeerAdmissionGate.detailed, 8)
        XCTAssertEqual(PeerAdmissionGate.every, 100)
    }

    /// 记下来的「从哪儿来」：局域网里才有的地址记原文，别的只记类别——公网和运营商的地址不能跟着导出的诊断
    /// 流出去。判断拿到的仍然是原来的地址。
    func testOnlyLanAddressesAreNotedVerbatim() {
        let seen = Seen()
        let notes = RecordingNotes()
        let gate = gate(
            {
                seen.add($0)
                return false
            }, notes)
        let arrivals = [
            "192.168.1.66", "8.8.8.8", "100.64.1.2", "2001:db8::1", "fe80::1c2a%en0", "::ffff:10.1.2.3",
        ]
        for address in arrivals { _ = gate.admits(connection(from: address), on: "http") }
        XCTAssertEqual(
            notes.notes.map { $0.fields[1].value },
            ["192.168.1.66", "<non-lan>", "<non-lan>", "<non-lan>", "fe80::1c2a", "10.1.2.3"])
        XCTAssertEqual(
            seen.all, ["192.168.1.66", "8.8.8.8", "100.64.1.2", "2001:db8::1", "fe80::1c2a", "10.1.2.3"],
            "判断拿到的是地址本身，公网的也是")
    }

    /// 直接拿没规整过的地址来问也一样：先规整再分类，记下来的是规整后的写法。
    func testNotedNormalizesWhatItIsGiven() {
        XCTAssertEqual(PeerAdmissionGate.noted("FE80::1C2A%en0"), "fe80::1c2a")
        XCTAssertEqual(PeerAdmissionGate.noted("::ffff:192.168.1.5"), "192.168.1.5")
        XCTAssertEqual(PeerAdmissionGate.noted("::FFFF:8.8.8.8"), "<non-lan>")
        XCTAssertEqual(PeerAdmissionGate.noted("2001:DB8::1%en0"), "<non-lan>")
    }

    /// 哪些算局域网里的地址：私有地址、链路本地、回环；边上的一个都不多认。认不出是地址的也只记类别。
    func testWhichAddressesCountAsLan() {
        for lan in [
            "10.0.0.1", "10.255.255.255", "172.16.0.1", "172.31.255.255", "192.168.0.1", "192.168.255.255",
            "169.254.3.4", "127.0.0.1", "127.9.9.9", "::1", "fe80::1", "fe80::abcd:1234:5678:9abc", "febf::1",
            "fe90::2", "fea0::3",
        ] {
            XCTAssertEqual(PeerAdmissionGate.noted(lan), lan, "\(lan) 是局域网里的地址，记原文")
        }
        for other in [
            "9.255.255.255", "11.0.0.1", "172.15.255.255", "172.32.0.1", "192.167.1.1", "192.169.1.1",
            "169.253.1.1", "169.255.1.1", "100.64.0.1", "100.127.255.255", "1.1.1.1", "203.0.113.7",
            "126.1.1.1", "128.0.0.1", "0.0.0.0", "255.255.255.255",
            "2001:db8::1", "fec0::1", "fe7f::1", "fc00::1", "fd12:3456::1", "::", "::2", "ff02::1", "fe80",
            "fe80:", "fe8::1", "fe80::zz", "fe80::1 extra", "10.0.0.9\n伪造的一行 x=1", "", "localhost",
            "fe801::1", "fe80ab", "fe80abcd:1::2",
            String(repeating: "fe80:", count: 20),
        ] {
            XCTAssertEqual(PeerAdmissionGate.noted(other), "<non-lan>", "\(other) 不记原文")
        }
    }

    /// 没地方记（运行环境里没有记录）：照样判断、照样数。
    func testWithoutNotesTheGateStillDecidesAndCounts() {
        let gate = PeerAdmissionGate(topic: "some.listener.rejected", admission: { _ in false }, notes: nil)
        XCTAssertFalse(gate.admits(connection(from: "10.0.0.9"), on: "http"))
        XCTAssertEqual(gate.rejectedCounts, ["http": 1])
    }

    /// 很多条连接同时过门：数不丢。
    func testConcurrentArrivalsAreAllCounted() async {
        let gate = gate({ $0 == "127.0.0.1" }, RecordingNotes())
        let admitted = Counter()
        await withTaskGroup(of: Void.self) { group in
            for index in 0..<400 {
                group.addTask {
                    let address = index % 4 == 0 ? "127.0.0.1" : "192.168.43.\(index % 200)"
                    let transport = InMemoryTransport.pair(bSeesPeerAt: address).1
                    if gate.admits(transport, on: index % 2 == 0 ? "control" : "media") { admitted.add() }
                }
            }
        }
        XCTAssertEqual(admitted.count, 100)
        XCTAssertEqual(gate.rejectedCounts.values.reduce(0, +), 300)
    }

    // MARK: 只收这几个地址

    func testOnlyAdmitsTheListedAddresses() {
        let admission = PeerAdmissions.only(["127.0.0.1", "172.20.10.1"])
        XCTAssertTrue(admission("127.0.0.1"))
        XCTAssertTrue(admission("172.20.10.1"))
        XCTAssertFalse(admission("172.20.10.2"), "同一网段的另一台不收")
        XCTAssertFalse(admission("127.0.0.2"), "没列出来的回环地址也不收：这道判断只认列出来的")
        XCTAssertFalse(admission(""), "空串不是地址")
    }

    /// 两边都规整了再比：列的时候写成映射地址、带作用域、大写，来的时候写成哪样都对得上。
    func testOnlyComparesNormalizedAddresses() {
        let admission = PeerAdmissions.only(["::ffff:172.20.10.1", "FE80::1%en0"])
        XCTAssertTrue(admission("172.20.10.1"))
        XCTAssertTrue(admission("::FFFF:172.20.10.1"))
        XCTAssertTrue(admission("fe80::1"))
        XCTAssertTrue(admission("fe80::1%bridge100"))
        XCTAssertFalse(admission("fe80::2"))
    }

    /// 报不出地址的不收；一个地址都没列就是谁都不收。
    func testOnlyRefusesAnUnknownAddressAndAnEmptyListAdmitsNobody() {
        XCTAssertFalse(PeerAdmissions.only(["127.0.0.1"])(nil))
        let nobody = PeerAdmissions.only([])
        XCTAssertFalse(nobody("127.0.0.1"))
        XCTAssertFalse(nobody(nil))
    }

    // MARK: 只收回环

    func testLoopbackOnlyAdmitsLoopbackInBothFamiliesAndNothingElse() {
        let admission = PeerAdmissions.loopbackOnly
        for own in ["127.0.0.1", "127.8.9.10", "127.255.255.255", "::1", "::ffff:127.0.0.1"] {
            XCTAssertTrue(admission(own), "\(own) 是回环")
        }
        for other in ["126.0.0.1", "128.0.0.1", "10.0.0.1", "172.20.10.1", "::2", "fe80::1", "", "localhost"]
        {
            XCTAssertFalse(admission(other), "\(other) 不是回环")
        }
        XCTAssertFalse(admission(nil), "报不出地址的不收")
    }

    // MARK: 只收本机

    /// 回环地址总是收；本机网卡上的地址收；同一网段的别的地址不收；报不出地址的不收。
    func testThisDeviceMeansLoopbackAndItsOwnAddresses() {
        let admission = PeerAdmissions.thisDevice(
            addresses([("bridge100", "172.20.10.1", 28), ("en0", "192.168.1.23", 24)]))
        for own in ["127.0.0.1", "127.8.9.10", "::1", "172.20.10.1", "192.168.1.23", "::ffff:172.20.10.1"] {
            XCTAssertTrue(admission(own), "\(own) 是本机")
        }
        for other in [
            "172.20.10.2", "192.168.1.24", "10.0.0.1", "fe80::1", "::2", "128.0.0.1", "", "127.0.0",
        ] {
            XCTAssertFalse(admission(other), "\(other) 不是本机")
        }
        XCTAssertFalse(admission(nil), "报不出地址的不收")
    }

    /// 一块网卡都没有（没连网）：只剩回环。
    func testThisDeviceWithNoInterfacesIsLoopbackOnly() {
        let admission = PeerAdmissions.thisDevice(addresses([]))
        XCTAssertTrue(admission("127.0.0.1"))
        XCTAssertTrue(admission("::1"))
        XCTAssertFalse(admission("172.20.10.1"))
    }

    /// 本机地址每次现问：开了热点之后新地址马上认，关了之后马上不认。
    func testThisDeviceFollowsAddressChanges() {
        let provider = addresses([("en0", "192.168.1.23", 24)])
        let admission = PeerAdmissions.thisDevice(provider)
        XCTAssertFalse(admission("172.20.10.1"))

        provider.set([LocalAddress(interfaceName: "bridge100", address: "172.20.10.1", prefixLength: 28)])
        XCTAssertTrue(admission("172.20.10.1"), "热点开了")
        XCTAssertFalse(admission("192.168.1.23"), "原来那块网卡的地址没了")

        provider.set([])
        XCTAssertFalse(admission("172.20.10.1"), "热点关了")
    }

    /// 监听口不限本机地址之后，系统可能经本机的 IPv6 地址来连自己（按广播解析出来的地址常常就是 IPv6 的）：
    /// 本机网卡上的 IPv6 地址也认，链路本地的在内；写法不同（带网卡名、大写、展开）是同一个地址；
    /// 别人的 IPv6 地址不认。
    func testThisDeviceKnowsItsOwnIPv6AddressesHoweverTheyAreWritten() {
        let provider = VirtualLocalAddresses(
            [LocalAddress(interfaceName: "en0", address: "192.168.1.23", prefixLength: 24)],
            ipv6: ["fe80::1c2a:3b4c:5d6e:7f80%en0", "2001:db8:18:ab00:0:0:0:12"])
        let admission = PeerAdmissions.thisDevice(provider)
        for own in [
            "fe80::1c2a:3b4c:5d6e:7f80", "fe80::1c2a:3b4c:5d6e:7f80%en0", "FE80::1C2A:3B4C:5D6E:7F80%en0",
            "fe80:0:0:0:1c2a:3b4c:5d6e:7f80", "fe80:0000:0000:0000:1c2a:3b4c:5d6e:7f80%bridge100",
            "2001:db8:18:ab00::12", "2001:0db8:0018:ab00:0000:0000:0000:0012", "::1", "0:0:0:0:0:0:0:1",
            "192.168.1.23", "127.0.0.1",
        ] {
            XCTAssertTrue(admission(own), "\(own) 是本机")
        }
        for other in [
            "fe80::1c2a:3b4c:5d6e:7f81", "fe80::1", "2001:db8:18:ab00::13", "2001:db8:18:ab01::12", "::",
            "::2", "fe80::1c2a:3b4c:5d6e", "fe80::1c2a:3b4c:5d6e:7f80:1:2:3:4", "fe80::1c2a::7f80",
            "fe80::1c2a:3b4c:5d6e:7f80 ", "192.168.1.24",
        ] {
            XCTAssertFalse(admission(other), "\(other) 不是本机")
        }
    }

    /// IPv6 地址也是每次现问；没给 IPv6 地址的（默认）一个也不认，回环除外。
    func testThisDeviceFollowsIPv6AddressChangesAndKnowsNoneByDefault() {
        let provider = addresses([("en0", "192.168.1.23", 24)])
        let admission = PeerAdmissions.thisDevice(provider)
        XCTAssertFalse(admission("fe80::abcd"))
        XCTAssertTrue(admission("::1"))

        provider.setIPv6(["fe80::abcd%en0"])
        XCTAssertTrue(admission("fe80::abcd"), "网卡拿到了链路本地地址")
        provider.setIPv6([])
        XCTAssertFalse(admission("fe80::abcd"), "地址没了")

        /// 只实现了 IPv4 那一半的地址来源：IPv6 的一个也没有。
        struct OnlyIPv4: LocalAddressProvider {
            func currentAddresses() -> [LocalAddress] {
                [LocalAddress(interfaceName: "en0", address: "10.0.0.9", prefixLength: 24)]
            }
        }
        let plain = PeerAdmissions.thisDevice(OnlyIPv4())
        XCTAssertTrue(plain("10.0.0.9"))
        XCTAssertFalse(plain("fe80::abcd"))
        XCTAssertEqual(OnlyIPv4().currentIPv6Addresses(), [])
    }

    /// IPv6 地址的文字写法拆成八组数：同一个地址的各种写法拆出来一样；不是 IPv6 地址的拆不出来。
    func testIPv6GroupsReadEveryWritingOfTheSameAddressAlike() {
        XCTAssertEqual(PeerAddress.ipv6Groups("fe80::1"), [0xFE80, 0, 0, 0, 0, 0, 0, 1])
        XCTAssertEqual(PeerAddress.ipv6Groups("fe80:0:0:0:0:0:0:1"), [0xFE80, 0, 0, 0, 0, 0, 0, 1])
        XCTAssertEqual(PeerAddress.ipv6Groups("FE80::0001"), [0xFE80, 0, 0, 0, 0, 0, 0, 1])
        XCTAssertEqual(PeerAddress.ipv6Groups("::1"), [0, 0, 0, 0, 0, 0, 0, 1])
        XCTAssertEqual(PeerAddress.ipv6Groups("::"), [0, 0, 0, 0, 0, 0, 0, 0])
        XCTAssertEqual(PeerAddress.ipv6Groups("1::"), [1, 0, 0, 0, 0, 0, 0, 0])
        XCTAssertEqual(PeerAddress.ipv6Groups("1:2:3:4:5:6:7::"), [1, 2, 3, 4, 5, 6, 7, 0])
        XCTAssertEqual(PeerAddress.ipv6Groups("::2:3:4:5:6:7:8"), [0, 2, 3, 4, 5, 6, 7, 8])
        XCTAssertEqual(
            PeerAddress.ipv6Groups("2001:db8:18:ab00:1:2:3:ffff"),
            [0x2001, 0x0DB8, 0x18, 0xAB00, 1, 2, 3, 0xFFFF])
        for bad in [
            "", "1", "192.168.1.1", "fe80", "fe80:", ":fe80::1", "fe80::1:", "fe80:::1", "fe80::1::2",
            "1:2:3:4:5:6:7", "1:2:3:4:5:6:7:8:9", "1:2:3:4:5:6:7:8::", "::1:2:3:4:5:6:7:8", "fe80::12345",
            "fe80::g", "fe80::1%en0", "fe80::-1", "fe80::+1", "::ffff:1.2.3.4", "fe80:: 1", "fe80::1 ",
        ] {
            XCTAssertNil(PeerAddress.ipv6Groups(bad), bad.debugDescription)
        }
    }

    // MARK: 只收同一个网段的

    /// 按每块网卡自己的前缀长度算：热点是 /28（172.20.10.0–15），家里是 /24。
    func testSameSubnetUsesEachInterfacesOwnPrefix() {
        let admission = PeerAdmissions.sameSubnet(
            as: addresses([("bridge100", "172.20.10.1", 28), ("en0", "192.168.1.23", 24)]))
        for inside in [
            "172.20.10.2", "172.20.10.15", "172.20.10.1", "192.168.1.1", "192.168.1.254", "127.0.0.1", "::1",
        ] {
            XCTAssertTrue(admission(inside), "\(inside) 在本机的网段上（或是回环）")
        }
        for outside in ["172.20.10.16", "172.20.11.2", "192.168.2.1", "10.0.0.1", "fe80::1", "", "172.20.10"]
        {
            XCTAssertFalse(admission(outside), "\(outside) 不在本机的网段上")
        }
        XCTAssertFalse(admission(nil), "报不出地址的不收")
    }

    /// 本机的哪些地址算数由调用方筛：只算热点那块网卡，家里 Wi‑Fi 上的设备就不算；蜂窝那一侧筛掉之后，
    /// 运营商内网里和手机「同一个网段」的地址也不算。
    func testSameSubnetCountsOnlyTheLocalAddressesTheCallerLetsThrough() {
        let provider = addresses([
            ("bridge100", "172.20.10.1", 28), ("en0", "192.168.1.23", 24), ("pdp_ip0", "10.83.7.9", 8),
        ])
        let hotspotOnly = PeerAdmissions.sameSubnet(as: provider) { $0.interfaceName == "bridge100" }
        XCTAssertTrue(hotspotOnly("172.20.10.2"))
        XCTAssertFalse(hotspotOnly("192.168.1.24"), "没筛进来的那块网卡上的不收")
        XCTAssertTrue(hotspotOnly("127.0.0.1"), "回环照收")

        let everything = PeerAdmissions.sameSubnet(as: provider)
        XCTAssertTrue(everything("10.200.1.1"), "不筛的话，蜂窝那一侧的网段也算（所以调用方要筛）")
        let lanOnly = PeerAdmissions.sameSubnet(as: provider) { !$0.interfaceName.hasPrefix("pdp_ip") }
        XCTAssertFalse(lanOnly("10.200.1.1"), "筛掉蜂窝那块之后不算")
        XCTAssertTrue(lanOnly("192.168.1.24") && lanOnly("172.20.10.2"))
    }

    /// 前缀长度的两头：/32 只有它自己，/1 是半个地址空间，/0 和别的不像话的数不作数。本机地址写得不规范也不作数。
    func testSameSubnetPrefixEdges() {
        XCTAssertTrue(PeerAdmissions.sameSubnet(as: addresses([("en0", "10.1.2.3", 32)]))("10.1.2.3"))
        XCTAssertFalse(PeerAdmissions.sameSubnet(as: addresses([("en0", "10.1.2.3", 32)]))("10.1.2.4"))
        let half = PeerAdmissions.sameSubnet(as: addresses([("en0", "10.1.2.3", 1)]))
        XCTAssertTrue(half("127.255.255.254") && half("1.2.3.4"))
        XCTAssertFalse(half("128.0.0.1"))
        for bad in [0, -1, 33] {
            XCTAssertFalse(
                PeerAdmissions.sameSubnet(as: addresses([("en0", "10.1.2.3", bad)]))("10.1.2.3"),
                "前缀长度 \(bad) 不作数")
        }
        XCTAssertFalse(PeerAdmissions.sameSubnet(as: addresses([("en0", "10.1.2", 24)]))("10.1.2.3"))
    }

    /// 本机地址每次现问。
    func testSameSubnetFollowsAddressChanges() {
        let provider = addresses([])
        let admission = PeerAdmissions.sameSubnet(as: provider)
        XCTAssertFalse(admission("172.20.10.2"))
        provider.set([LocalAddress(interfaceName: "bridge100", address: "172.20.10.1", prefixLength: 28)])
        XCTAssertTrue(admission("172.20.10.2"))
        provider.set([])
        XCTAssertFalse(admission("172.20.10.2"))
    }

    // MARK: 地址怎么认

    /// 点分十进制只认规范写法：四段，每段一到三位数字、不超过 255。
    func testOnlyCanonicalDottedQuadsAreRead() {
        XCTAssertEqual(PeerAdmissions.ipv4Bits("1.2.3.4"), 0x0102_0304)
        XCTAssertEqual(PeerAdmissions.ipv4Bits("255.255.255.255"), 0xFFFF_FFFF)
        XCTAssertEqual(PeerAdmissions.ipv4Bits("0.0.0.0"), 0)
        XCTAssertEqual(PeerAdmissions.ipv4Bits("10.0.100.9"), 0x0A00_6409)
        for text in [
            "127.0.0", "127.0.0.1.5", "127.+0.0.1", "127.0.0.256", "127.0.0.", "127.0.0.0001", "127.0.0.1 ",
            "127.0.0.1000", "127.0.0.99999999999999999999", "127..0.1",
            "x127.0.0.1", "127.0.0.１", "", "::1", "1.2.3.-4", "010.0.0.1", "10.00.0.1", "10.0.0.01",
        ] {
            XCTAssertNil(PeerAdmissions.ipv4Bits(text), "\(text) 不该读得出来")
        }
    }

    /// IPv6 的回环地址按八组数认：展开的写法也是它。
    func testLoopbackLookalikesAreNotLoopback() {
        for text in ["127.0.0.1", "127.255.0.9", "::1", "0:0:0:0:0:0:0:1", "::0001"] {
            XCTAssertTrue(PeerAdmissions.isLoopback(text), "\(text) 是回环")
        }
        for text in [
            "1270.0.0.1", "12.7.0.0", "128.0.0.1", "126.255.255.255", "::", "::11", "0:0:0:0:0:0:1:1", "1::1",
            "::1 ", "::1%lo0", "0:0:0:0:0:0:0:0:1",
        ] {
            XCTAssertFalse(PeerAdmissions.isLoopback(text), "\(text) 不该算回环")
        }
    }

    private final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [String?] = []
        func add(_ address: String?) { lock.withLock { list.append(address) } }
        var all: [String?] { lock.withLock { list } }
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func add() { lock.withLock { value += 1 } }
        var count: Int { lock.withLock { value } }
    }
}
