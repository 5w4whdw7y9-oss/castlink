#if canImport(Network)
import CastLinkPorts
import XCTest

@testable import AppleNetworking

/// 「把本地地址钉在和车机同一 /24 的那块网卡上」挑的是哪一个地址（`NWTransportFabric.pickLocalIPv4`）。
/// 纯挑选，不碰网卡：给一张本机地址表，看挑出来的是谁。
final class NWLocalAddressPickTests: XCTestCase {
    private func address(_ interface: String, _ text: String) -> LocalAddress {
        LocalAddress(interfaceName: interface, address: text, prefixLength: 24)
    }

    private func pick(_ peer: String, among candidates: [LocalAddress]) -> String? {
        NWTransportFabric.pickLocalIPv4(inSameSubnet24As: peer, among: candidates)
    }

    func testPicksTheAddressOnTheSameSubnetAsTheCar() {
        let table = [address("en0", "192.168.1.23"), address("bridge100", "192.168.43.77")]
        XCTAssertEqual(pick("192.168.43.1", among: table), "192.168.43.77")
        XCTAssertEqual(pick("192.168.1.1", among: table), "192.168.1.23")
        XCTAssertNil(pick("192.168.2.1", among: table))
    }

    /// 运营商分的地址恰好和车机同一个 /24、又排在前面：不拿蜂窝那一个，拿后面局域网的。
    func testACellularAddressOnTheSameSubnetIsPassedOver() {
        let table = [address("pdp_ip0", "10.20.30.5"), address("en0", "10.20.30.9")]
        XCTAssertEqual(pick("10.20.30.1", among: table), "10.20.30.9")
    }

    func testATunnelAddressOnTheSameSubnetIsPassedOver() {
        let table = [
            address("utun3", "10.8.0.2"), address("ipsec0", "10.8.0.3"), address("en0", "10.8.0.40"),
        ]
        XCTAssertEqual(pick("10.8.0.1", among: table), "10.8.0.40")
    }

    /// 那个网段上只有蜂窝和隧道：没有可用的，调用方据此报「连不上」而不是钉到错的网卡上。
    func testOnlyCellularAndTunnelAddressesOnThatSubnetMeansNone() {
        let table = [
            address("pdp_ip0", "10.20.30.5"), address("utun0", "10.20.30.6"), address("en0", "192.168.1.23"),
        ]
        XCTAssertNil(pick("10.20.30.1", among: table))
    }

    /// 只按网卡的种类排除，不按地址段：不是私有段的热点、链路本地、回环照旧挑得到。
    func testOtherKindsOfAddressesStillCount() {
        XCTAssertEqual(pick("192.0.2.1", among: [address("en0", "192.0.2.50")]), "192.0.2.50")
        XCTAssertEqual(pick("169.254.7.1", among: [address("en0", "169.254.7.20")]), "169.254.7.20")
        XCTAssertEqual(pick("127.0.0.9", among: [address("lo0", "127.0.0.1")]), "127.0.0.1")
    }

    func testTheFirstMatchInTheGivenOrderWins() {
        let table = [address("en1", "192.168.43.10"), address("en0", "192.168.43.20")]
        XCTAssertEqual(pick("192.168.43.1", among: table), "192.168.43.10")
    }

    func testAPeerThatIsNotADottedQuadMeansNone() {
        let table = [address("en0", "192.168.1.23")]
        for peer in ["", "192.168.1", "192.168.1.1.1", "car.local", "fe80::1"] {
            XCTAssertNil(pick(peer, among: table), peer)
        }
    }
}
#endif
