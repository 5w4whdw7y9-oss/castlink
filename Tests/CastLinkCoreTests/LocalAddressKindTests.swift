import CastLinkPorts
import XCTest

/// 本机地址是哪一类网络：先看网卡名，再看地址段；诊断里蜂窝、VPN、公网不写地址原文。
final class LocalAddressKindTests: XCTestCase {
    private func kind(_ address: String, on interface: String) -> LocalAddress.Kind {
        LocalAddress(interfaceName: interface, address: address, prefixLength: 24).kind
    }

    func testTheInterfaceDecidesBeforeTheAddress() {
        XCTAssertEqual(kind("10.20.30.40", on: "pdp_ip0"), .cellular, "运营商也分 10.x：看网卡")
        XCTAssertEqual(kind("100.72.1.9", on: "pdp_ip1"), .cellular)
        XCTAssertEqual(kind("10.8.0.2", on: "utun3"), .vpn)
        XCTAssertEqual(kind("172.16.5.2", on: "ipsec0"), .vpn)
        XCTAssertEqual(kind("10.64.0.1", on: "ppp0"), .vpn)
        XCTAssertEqual(kind("10.0.0.7", on: "rmnet_data0"), .cellular)
        XCTAssertEqual(kind("10.7.0.2", on: "wg0"), .vpn)
    }

    func testOtherwiseTheAddressRangeDecides() {
        XCTAssertEqual(kind("192.168.1.23", on: "en0"), .lan)
        XCTAssertEqual(kind("172.20.10.1", on: "bridge100"), .lan)
        XCTAssertEqual(kind("10.0.0.42", on: "enp0s31f6"), .lan)
        XCTAssertEqual(kind("172.31.255.1", on: "en0"), .lan)
        XCTAssertEqual(kind("172.32.0.9", on: "en0"), .publicAddress, "172.16–172.31 之外不是私有地址")
        XCTAssertEqual(kind("100.72.1.9", on: "en0"), .publicAddress, "运营商的 100.64/10 不是局域网")
        XCTAssertEqual(kind("8.8.4.4", on: "en0"), .publicAddress)
        XCTAssertEqual(kind("169.254.3.7", on: "en0"), .linkLocal)
        XCTAssertEqual(kind("127.0.0.1", on: "lo0"), .loopback)
        XCTAssertEqual(kind("不是地址", on: "en0"), .publicAddress, "认不出的不当局域网")
    }

    func testDiagnosticsWriteOnlyLocalNetworkAddresses() {
        func text(_ address: String, on interface: String) -> String {
            LocalAddress(interfaceName: interface, address: address, prefixLength: 24).diagnosticText
        }
        XCTAssertEqual(text("192.168.1.23", on: "en0"), "192.168.1.23 en0")
        XCTAssertEqual(text("169.254.3.7", on: "en0"), "169.254.3.7 en0")
        XCTAssertEqual(text("127.0.0.1", on: "lo0"), "127.0.0.1 lo0")
        XCTAssertEqual(text("10.20.30.40", on: "pdp_ip0"), "<cellular> pdp_ip0")
        XCTAssertEqual(text("10.8.0.2", on: "utun3"), "<vpn> utun3")
        XCTAssertEqual(text("8.8.4.4", on: "en0"), "<public> en0")
    }
}
