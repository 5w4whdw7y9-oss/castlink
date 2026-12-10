import CastLinkPorts
import Foundation
import SystemRuntime
import XCTest

/// 本机地址端口的真实实现，读的是这台机器真的网卡。
final class SystemLocalAddressesTests: XCTestCase {
    func testAddressesAreUsableIPv4AndNeverLoopback() {
        let addresses = SystemLocalAddresses().currentAddresses()
        for address in addresses {
            XCTAssertTrue(ServiceInstance.isIPv4Literal(address.address), "\(address)")
            XCTAssertFalse(address.address.hasPrefix("127."), "不含回环地址：\(address)")
            XCTAssertFalse(address.interfaceName.isEmpty)
            XCTAssertTrue((1...32).contains(address.prefixLength), "\(address)")
        }
        let sorted = addresses.sorted { ($0.interfaceName, $0.address) < ($1.interfaceName, $1.address) }
        XCTAssertEqual(addresses, sorted, "顺序稳定：按网卡名、再按地址")
        XCTAssertEqual(Set(addresses).count, addresses.count, "没有重复")
        XCTAssertEqual(SystemLocalAddresses().currentAddresses(), addresses, "连读两次结果一致")
    }

    /// IPv6 的那一半（给「来的是不是本机自己」用）：每个都是规整的 IPv6 写法——不带 `%网卡`、小写、拆得出八组数；
    /// 没有回环地址；链路本地地址的第二组是 0（苹果平台的网卡列表会把网卡编号塞在那里，要清掉，不然和连接
    /// 上报的对端地址对不上）；没有重复，连读两次一致。这台机器没有 IPv6 地址时列表是空的，也算过。
    func testIPv6AddressesAreNormalizedAndNeverLoopback() {
        let addresses = SystemLocalAddresses().currentIPv6Addresses()
        for address in addresses {
            XCTAssertEqual(PeerAddress.normalized(address), address, "已经是规整的写法：\(address)")
            let groups = PeerAddress.ipv6Groups(address)
            XCTAssertNotNil(groups, "拆得出八组数：\(address)")
            XCTAssertNotEqual(groups, [0, 0, 0, 0, 0, 0, 0, 1], "不含回环地址")
            if let groups, groups[0] & 0xFFC0 == 0xFE80 {
                XCTAssertEqual(Array(groups[1...3]), [0, 0, 0], "链路本地地址里不带网卡编号：\(address)")
            }
        }
        XCTAssertEqual(Set(addresses).count, addresses.count, "没有重复")
        XCTAssertEqual(addresses, addresses.sorted(), "顺序稳定")
        XCTAssertEqual(SystemLocalAddresses().currentIPv6Addresses(), addresses, "连读两次结果一致")
    }

    #if os(Linux)
    /// IPv6 那一半也和 `ip` 命令对账。
    func testIPv6AgreesWithTheIPCommand() throws {
        guard
            let tool = ["/usr/sbin/ip", "/sbin/ip", "/usr/bin/ip", "/bin/ip"].first(where: {
                FileManager.default.isExecutableFile(atPath: $0)
            })
        else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = ["-6", "-o", "addr", "show", "up"]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)

        // 每行形如：`2: eth0    inet6 fe80::5054:ff:fe12:3456/64 scope link`
        var expected = Set<[UInt16]>()
        for line in output.split(separator: "\n") {
            let fields = line.split(separator: " ", omittingEmptySubsequences: true)
            guard fields.count >= 4, fields[2] == "inet6", fields[1] != "lo" else { continue }
            let cidr = fields[3].split(separator: "/")
            guard let groups = PeerAddress.ipv6Groups(String(cidr[0])) else {
                return XCTFail("`ip` 给的地址拆不出来：\(fields[3])")
            }
            expected.insert(groups)
        }
        let listed = Set(SystemLocalAddresses().currentIPv6Addresses().compactMap(PeerAddress.ipv6Groups))
        XCTAssertEqual(listed, expected)
    }

    /// 与 `ip` 命令的输出对账：同一台机器、同一时刻，两条路读到的应是同一组地址。
    /// 机器上没有 `ip` 命令时这条不对账（上面那条结构性检查照跑）。
    func testAgreesWithTheIPCommand() throws {
        guard
            let tool = ["/usr/sbin/ip", "/sbin/ip", "/usr/bin/ip", "/bin/ip"].first(where: {
                FileManager.default.isExecutableFile(atPath: $0)
            })
        else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = ["-4", "-o", "addr", "show", "up"]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)

        // 每行形如：`2: eth0    inet 192.0.2.10/24 brd 192.0.2.255 scope global eth0`
        var expected = Set<LocalAddress>()
        for line in output.split(separator: "\n") {
            let fields = line.split(separator: " ", omittingEmptySubsequences: true)
            guard fields.count >= 4, fields[2] == "inet" else { continue }
            let cidr = fields[3].split(separator: "/")
            guard cidr.count == 2, let prefix = Int(cidr[1]), !cidr[0].hasPrefix("127.") else { continue }
            expected.insert(
                LocalAddress(interfaceName: String(fields[1]), address: String(cidr[0]), prefixLength: prefix)
            )
        }
        XCTAssertEqual(Set(SystemLocalAddresses().currentAddresses()), expected)
    }
    #endif
}
