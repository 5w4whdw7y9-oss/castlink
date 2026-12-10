import CastLinkCore
import CastLinkPorts
import Foundation
import XCTest

@testable import CastLinkAppCore

final class ReceiverListTests: XCTestCase {
    private let easyConn = SinkID("easyconn.reverse")
    private let carLife = SinkID("carlife")
    private let browser = SinkID("browser.receiver")

    private func peer(_ name: String, id: String, sink: SinkID, identity: String? = nil) -> DiscoveredPeer {
        DiscoveredPeer(id: id, name: name, sinkID: sink, identity: identity)
    }

    func testAppearUpdateDisappear() {
        var list = ReceiverList()
        XCTAssertTrue(list.rows.isEmpty)

        list.apply(.appeared(peer("车机", id: "10.0.0.5:10930", sink: easyConn)), from: easyConn)
        XCTAssertEqual(list.rows.map(\.peer.name), ["车机"])
        XCTAssertEqual(list.rows[0].id, "easyconn.reverse|10.0.0.5:10930")

        list.apply(.updated(peer("宽屏车机", id: "10.0.0.5:10930", sink: easyConn)), from: easyConn)
        XCTAssertEqual(list.rows.map(\.peer.name), ["宽屏车机"], "同一行，名字换了")

        list.apply(.disappeared(id: "10.0.0.5:10930"), from: easyConn)
        XCTAssertTrue(list.rows.isEmpty)
        list.apply(.disappeared(id: "从没出现过"), from: easyConn)
        XCTAssertTrue(list.rows.isEmpty)
    }

    /// 不同协议下标识相同的两个接收端是两行；一个消失不带走另一个。
    func testSamePeerIDUnderTwoProtocolsStaysSeparate() {
        var list = ReceiverList()
        list.apply(.appeared(peer("亿连", id: "10.0.0.5:7000", sink: easyConn)), from: easyConn)
        list.apply(.appeared(peer("CarLife", id: "10.0.0.5:7000", sink: carLife)), from: carLife)
        XCTAssertEqual(list.rows.count, 2)
        list.apply(.disappeared(id: "10.0.0.5:7000"), from: easyConn)
        XCTAssertEqual(list.rows.map(\.peer.name), ["CarLife"])
    }

    func testLastUsedComesFirstThenByNameStably() {
        let remembered = RememberedReceiver(sinkID: "easyconn.reverse", identity: "HU-2", name: "我的车")
        var list = ReceiverList(lastUsed: remembered)
        list.apply(.appeared(peer("乙", id: "b", sink: easyConn, identity: "HU-1")), from: easyConn)
        list.apply(.appeared(peer("甲", id: "a2", sink: carLife)), from: carLife)
        list.apply(.appeared(peer("我的车", id: "c", sink: easyConn, identity: "HU-2")), from: easyConn)
        list.apply(.appeared(peer("甲", id: "a1", sink: browser)), from: browser)

        // 「乙」的码位小于「甲」；两个「甲」名字相同，按行标识排。
        XCTAssertEqual(
            list.rows.map(\.id),
            ["easyconn.reverse|c", "easyconn.reverse|b", "browser.receiver|a1", "carlife|a2"])
        XCTAssertEqual(list.rows.map(\.isLastUsed), [true, false, false, false])
        XCTAssertEqual(list.row(matching: remembered)?.peer.id, "c")

        list.setLastUsed(nil)
        XCTAssertEqual(list.rows.map(\.isLastUsed), [false, false, false, false])
        XCTAssertEqual(list.rows.first?.peer.name, "乙", "没有「上次用过」时纯按名字排")
        XCTAssertEqual(list.row(matching: remembered)?.isLastUsed, false, "车还在表里，只是不再标「上次用过」")
        list.apply(.disappeared(id: "c"), from: easyConn)
        XCTAssertNil(list.row(matching: remembered), "车不在表里就找不到")
    }

    func testDiscoveryIssuesAreTrackedPerProtocol() {
        var list = ReceiverList()
        list.apply(.appeared(peer("浏览器接收页", id: "browser-receiver", sink: browser)), from: browser)

        list.discoveryEnded(for: browser, error: nil)
        XCTAssertTrue(list.issues.isEmpty, "对端固定的协议报完就结束，不算问题")
        XCTAssertEqual(list.rows.count, 1, "它报过的接收端仍然有效")

        list.discoveryEnded(for: easyConn, error: ServiceDiscoveryError.permissionDenied)
        list.discoveryEnded(for: carLife, error: ServiceDiscoveryError.unavailable("mDNS 守护进程不在"))
        XCTAssertEqual(list.issues[easyConn], .localNetworkPermissionDenied)
        guard case .unavailable(let text)? = list.issues[carLife] else { return XCTFail("应记为不可用") }
        XCTAssertTrue(text.contains("mDNS"))
    }

    func testRestartingDiscoveryClearsThatProtocolOnly() {
        var list = ReceiverList()
        list.apply(.appeared(peer("车机", id: "10.0.0.5:10930", sink: easyConn)), from: easyConn)
        list.apply(.appeared(peer("浏览器接收页", id: "browser-receiver", sink: browser)), from: browser)
        list.discoveryEnded(for: easyConn, error: ServiceDiscoveryError.permissionDenied)

        list.discoveryRestarted(for: easyConn)
        XCTAssertNil(list.issues[easyConn])
        XCTAssertEqual(list.rows.map(\.peer.name), ["浏览器接收页"], "只清重新开始的那个协议")
    }

    /// 重连前要找「同一台车现在在哪」：按身份找，地址变了也找得到。
    func testCurrentFindsTheSameReceiverAtItsNewAddress() {
        var list = ReceiverList()
        let original = peer("车机", id: "192.168.43.77:10930", sink: easyConn, identity: "HU-1")
        list.apply(.appeared(original), from: easyConn)
        XCTAssertEqual(list.current(of: original), original)

        list.apply(.disappeared(id: original.id), from: easyConn)
        XCTAssertNil(list.current(of: original), "下线了就找不到")

        let moved = peer("车机", id: "192.168.43.91:10930", sink: easyConn, identity: "HU-1")
        list.apply(.appeared(moved), from: easyConn)
        XCTAssertEqual(list.current(of: original), moved)

        let other = peer("别人的车", id: "192.168.43.77:10930", sink: easyConn, identity: "HU-2")
        list.apply(.appeared(other), from: easyConn)
        XCTAssertEqual(list.current(of: original), moved, "旧地址现在是另一台车，不能认错")

        let anonymous = peer("无名", id: "10.0.0.9:10930", sink: easyConn)
        XCTAssertNil(list.current(of: anonymous))
        list.apply(.appeared(anonymous), from: easyConn)
        XCTAssertEqual(list.current(of: anonymous), anonymous, "没有身份的只能按原来那一行找")
    }
}
