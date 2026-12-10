import CastLinkPorts
import XCTest

/// `Transport.peerAddress` 的写法：上层拿它和「我邀请的那个地址」直接比字符串，所以同一个地址只能有一种写法。
final class PeerAddressTests: XCTestCase {
    func testIPv4IsLeftAlone() {
        XCTAssertEqual(PeerAddress.normalized("192.168.43.1"), "192.168.43.1")
        XCTAssertEqual(PeerAddress.normalized("127.0.0.1"), "127.0.0.1")
    }

    /// 双栈套接字接到 IPv4 的对端时，系统给的是映射到 IPv6 的写法。
    func testIPv4MappedIPv6BecomesIPv4() {
        XCTAssertEqual(PeerAddress.normalized("::ffff:192.168.43.1"), "192.168.43.1")
        XCTAssertEqual(PeerAddress.normalized("::FFFF:10.0.0.7"), "10.0.0.7")
    }

    /// 链路本地地址带着网卡名，各机器叫法不同，去掉。
    func testScopeIsDropped() {
        XCTAssertEqual(PeerAddress.normalized("fe80::1c2:3ff:fe04:506%en0"), "fe80::1c2:3ff:fe04:506")
        XCTAssertEqual(PeerAddress.normalized("169.254.10.2%bridge100"), "169.254.10.2")
    }

    func testLettersAreLowercased() {
        XCTAssertEqual(PeerAddress.normalized("FE80::ABCD"), "fe80::abcd")
    }

    /// 长得像映射前缀、后面却不是 IPv4 的，不动。
    func testOnlyRealMappedAddressesAreRewritten() {
        XCTAssertEqual(PeerAddress.normalized("::ffff:1:2"), "::ffff:1:2")
        XCTAssertEqual(PeerAddress.normalized("::ffff:300.1.1.1"), "::ffff:300.1.1.1")
        XCTAssertEqual(PeerAddress.normalized("::1"), "::1")
    }

    /// 没有地址概念的实现（没写这个属性的）默认报 nil。
    func testTransportsWithoutAnAddressReportNil() {
        struct Plain: Transport {
            let incoming = AsyncStream<Data> { $0.finish() }
            func send(_ data: Data) async throws {}
            func close() async {}
        }
        XCTAssertNil(Plain().peerAddress)
    }
}
