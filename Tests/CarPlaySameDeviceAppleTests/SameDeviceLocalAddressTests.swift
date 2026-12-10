import CastLinkPorts
import XCTest

@testable import CarPlaySameDeviceApple

final class SameDeviceLocalAddressTests: XCTestCase {
    private func address(_ interface: String, _ address: String) -> LocalAddress {
        LocalAddress(interfaceName: interface, address: address, prefixLength: 24)
    }

    /// 手机同时连着 Wi‑Fi（`en0`）又开着个人热点（`172.20.10.1`）时优先走已验过的 Wi‑Fi 路径；
    /// 仅在没连 Wi‑Fi 时才走个人热点路径。
    func testWiFiWinsOverPersonalHotspotAndHotspotIsUsedWithoutWiFi() {
        let both = SameDeviceLocalAddress.choose(among: [
            address("en0", "192.168.1.23"), address("bridge100", "172.20.10.1"),
            address("pdp_ip0", "10.44.0.7"),
        ])
        XCTAssertEqual(
            both,
            SameDeviceLocalAddress.Choice(address: "192.168.1.23", interfaceName: "en0", kind: .wifi))

        let hotspotOnly = SameDeviceLocalAddress.choose(among: [
            address("bridge100", "172.20.10.1"), address("pdp_ip0", "10.44.0.7"),
        ])
        XCTAssertEqual(
            hotspotOnly,
            SameDeviceLocalAddress.Choice(address: "172.20.10.1", interfaceName: "bridge100", kind: .hotspot))
        // 认的是那个地址，不是网卡名：别的网卡名带着这个地址也算；同一网段里的别的地址不算。
        XCTAssertEqual(SameDeviceLocalAddress.choose(among: [address("ap1", "172.20.10.1")])?.kind, .hotspot)
        XCTAssertEqual(SameDeviceLocalAddress.choose(among: [address("en0", "172.20.10.3")])?.kind, .wifi)
    }

    func testTheKindSaysWhichRoadWasTaken() {
        typealias Kind = SameDeviceLocalAddress.Choice.Kind
        XCTAssertEqual(SameDeviceLocalAddress.choose(among: [address("en0", "192.168.1.23")])?.kind, .wifi)
        XCTAssertEqual(SameDeviceLocalAddress.choose(among: [address("en2", "192.168.7.4")])?.kind, .other)
        XCTAssertEqual(
            [Kind.hotspot, .wifi, .other].map(\.rawValue), ["hotspot", "wifi", "other"], "诊断里写的就是这几个词")
    }

    /// 热点没开时：Wi‑Fi 那块网卡优先于别的。
    func testWiFiWinsOverOtherInterfaces() {
        let picked = SameDeviceLocalAddress.preferred(among: [
            address("bridge100", "192.168.2.1"), address("en0", "192.168.1.23"),
            address("pdp_ip0", "10.44.0.7"),
        ])
        XCTAssertEqual(picked, "192.168.1.23")
    }

    func testWithoutWiFiTheFirstInterfaceByNameIsUsed() {
        let choice = SameDeviceLocalAddress.choose(among: [
            address("pdp_ip0", "10.44.0.7"), address("bridge100", "192.168.2.1"),
        ])
        XCTAssertEqual(choice?.address, "192.168.2.1")
        XCTAssertEqual(choice?.kind, .other)
    }

    /// 链路本地地址说明那块网卡没连上网；拿它告诉手机「来这儿连」没有用。
    func testLinkLocalAddressesAreNotUsedEvenOnWiFi() {
        XCTAssertNil(SameDeviceLocalAddress.preferred(among: [address("en0", "169.254.17.3")]))
        let picked = SameDeviceLocalAddress.preferred(among: [
            address("en0", "169.254.17.3"), address("en2", "192.168.7.4"),
        ])
        XCTAssertEqual(picked, "192.168.7.4")
    }

    /// 蜂窝、VPN 网卡上的地址一个都不用：运营商也会分 10.x，所以按网卡认，不按地址段。
    func testCellularAndVPNAddressesAreNeverUsed() {
        XCTAssertNil(SameDeviceLocalAddress.choose(among: [address("pdp_ip0", "10.44.0.7")]))
        XCTAssertNil(
            SameDeviceLocalAddress.choose(among: [
                address("utun3", "10.8.0.2"), address("ipsec0", "172.16.5.2"),
            ]))
        XCTAssertNil(
            SameDeviceLocalAddress.choose(among: [
                address("en0", "169.254.17.3"), address("pdp_ip0", "10.44.0.7"),
            ]),
            "Wi‑Fi 没连上、只剩蜂窝：不开口，记 no_local_address")
        XCTAssertEqual(
            SameDeviceLocalAddress.choose(among: [
                address("ap1", "10.44.0.7"), address("pdp_ip1", "10.44.0.8"),
            ])?
            .address, "10.44.0.7", "同一个 10.x 段：局域网网卡上的能用，蜂窝网卡上的不用")
    }

    func testNoAddressesMeansNoChoice() {
        XCTAssertNil(SameDeviceLocalAddress.preferred(among: []))
        XCTAssertNil(SameDeviceLocalAddress.preferred(among: [address("en0", "0.0.0.0")]))
    }

    /// 同一块网卡上有两个地址时，结果不随传进来的次序变。
    func testTheChoiceDoesNotDependOnInputOrder() {
        let one = address("en1", "192.168.5.9")
        let two = address("en1", "192.168.5.4")
        XCTAssertEqual(SameDeviceLocalAddress.preferred(among: [one, two]), "192.168.5.4")
        XCTAssertEqual(SameDeviceLocalAddress.preferred(among: [two, one]), "192.168.5.4")
    }

    /// 仅当 `en0` 局域网子网包含目标车机 IPv4 时返回 true（实车上见过：手机已经在车机热点的网段里）。
    func testReceiverIsOnCurrentWiFiChecksEn0IPv4Subnet() {
        let carHotspotEn0 = [
            address("en0", "192.168.43.65"), address("pdp_ip0", "10.44.0.7"),
        ]
        XCTAssertTrue(
            SameDeviceLocalAddress.receiverIsOnCurrentWiFi(
                endpoint: "192.168.43.1:10930", among: carHotspotEn0),
            "en0 已在车机热点 192.168.43.0/24 子网内")
        XCTAssertFalse(
            SameDeviceLocalAddress.receiverIsOnCurrentWiFi(
                endpoint: "192.168.44.1:10930", among: carHotspotEn0),
            "跨 /24 子网不算已在车机网上")

        // 实车上见过：旧址落在个人热点网段（bridge100），en0 却是车机热点：不算同网。
        let staleHotspotPeer = [
            address("en0", "192.168.43.65"),
            LocalAddress(interfaceName: "bridge100", address: "172.20.10.1", prefixLength: 28),
        ]
        XCTAssertFalse(
            SameDeviceLocalAddress.receiverIsOnCurrentWiFi(
                endpoint: "172.20.10.10:10930", among: staleHotspotPeer),
            "只认 en0，不把个人热点 bridge100 当作车机 Wi‑Fi")

        // 浏览器 / 蓝牙暂定 / 蜂窝 / 链路本地 en0 / 非法端点均为 false。
        XCTAssertFalse(
            SameDeviceLocalAddress.receiverIsOnCurrentWiFi(
                endpoint: "browser-receiver", among: carHotspotEn0))
        XCTAssertFalse(
            SameDeviceLocalAddress.receiverIsOnCurrentWiFi(endpoint: nil, among: carHotspotEn0))
        XCTAssertFalse(
            SameDeviceLocalAddress.receiverIsOnCurrentWiFi(
                endpoint: "192.168.43.1:10930", among: [address("pdp_ip0", "192.168.43.65")]))
        XCTAssertFalse(
            SameDeviceLocalAddress.receiverIsOnCurrentWiFi(
                endpoint: "169.254.1.1:10930", among: [address("en0", "169.254.1.2")]))

        // 非 /24 掩码（如 /16）按真实 prefixLength 匹配。
        let slash16 = [LocalAddress(interfaceName: "en0", address: "10.20.1.5", prefixLength: 16)]
        XCTAssertTrue(
            SameDeviceLocalAddress.receiverIsOnCurrentWiFi(endpoint: "10.20.99.1:10930", among: slash16))
        XCTAssertFalse(
            SameDeviceLocalAddress.receiverIsOnCurrentWiFi(endpoint: "10.21.1.1:10930", among: slash16))
    }
}
