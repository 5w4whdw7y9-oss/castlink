import CastLinkAppCore
import CastLinkAppDemo
import CastLinkCore
import CastLinkPresentation
import Simulation
import XCTest

/// 车机的名字是从网络上报来的：带换行、控制字符的，两台同名的，首页那一行怎么显示。
final class ReceiverNameTests: XCTestCase {
    private let chinese = CastPresentation(copy: .chineseSimplified)
    private static let easyConn = SinkID("easyconn.reverse")

    private func peer(_ name: String, host: String, identity: String) -> DiscoveredPeer {
        DiscoveredPeer(id: "\(host):10930", name: name, sinkID: Self.easyConn, identity: identity)
    }

    func testLineBreaksAndControlCharactersInANameDoNotReachTheScreen() {
        let named = { (name: String) in
            self.chinese.displayName(of: self.peer(name, host: "192.168.43.77", identity: "A"))
        }
        XCTAssertEqual(named("车机\n投屏\u{7}  HU\t1"), "车机 投屏 HU 1")
        XCTAssertEqual(named("  我的车  "), "我的车")
        XCTAssertEqual(named("\u{0}\n\u{7}"), "车机（192.168.43.77）", "什么都不剩：按地址叫它")
        XCTAssertEqual(named("👨‍👩‍👧 的车"), "👨‍👩‍👧 的车", "表情里的连接符留着")
    }

    func testTwoCarsWithTheSameNameAreToldApartByTheirAddresses() async {
        var snapshot = await DemoWorld(clock: VirtualClock()).controller.snapshot
        var list = ReceiverList(lastUsed: nil)
        list.apply(.appeared(peer("我的车", host: "192.168.43.77", identity: "A")), from: Self.easyConn)
        list.apply(.appeared(peer("我的车", host: "192.168.43.90", identity: "B")), from: Self.easyConn)
        list.apply(.appeared(peer("家里的车", host: "192.168.43.95", identity: "C")), from: Self.easyConn)
        snapshot.receivers = list
        let rows = chinese.castHome(snapshot, receiverProtocol: Self.easyConn).rows
        let subtitles = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0.subtitle) })
        XCTAssertEqual(subtitles["192.168.43.77:10930"], "未在投屏 · 192.168.43.77")
        XCTAssertEqual(subtitles["192.168.43.90:10930"], "未在投屏 · 192.168.43.90")
        XCTAssertEqual(subtitles["192.168.43.95:10930"], "未在投屏", "不同名的照旧")
    }
}
