import CastLinkAppCore
import CastLinkAppDemo
import CastLinkCore
import CastLinkPresentation
import Simulation
import XCTest

/// 首页好几台车机：正在操作的那一组不被挤走；正在投一台时，别的那几台不能点「开始投屏」。
final class HomeOrderTests: XCTestCase {
    private let chinese = CastPresentation(copy: .chineseSimplified)
    private static let easyConn = SinkID("easyconn.reverse")
    private let alpha = DiscoveredPeer(
        id: "192.168.43.10:10930", name: "Alpha", sinkID: SinkID("easyconn.reverse"), identity: "HU-A")
    private let bravo = DiscoveredPeer(
        id: "192.168.43.20:10930", name: "Bravo", sinkID: SinkID("easyconn.reverse"), identity: "HU-B")

    /// 控制器的列表：按「上次用过的在前，其余按名字」排。
    private func list(_ peers: [DiscoveredPeer], lastUsed: DiscoveredPeer? = nil) -> ReceiverList {
        var list = ReceiverList(
            lastUsed: lastUsed.map {
                RememberedReceiver(sinkID: $0.sinkID.raw, identity: $0.identity ?? "", name: $0.name)
            })
        for peer in peers { list.apply(.appeared(peer), from: Self.easyConn) }
        return list
    }

    private func titles(_ snapshot: CastSnapshot, order: [String]) -> [String] {
        chinese.castHome(snapshot, receiverProtocol: Self.easyConn, order: order).rows.map(\.title)
    }

    func testANewCarAppearsBelowInsteadOfPushingTheOthersDown() async {
        var snapshot = await DemoWorld(clock: VirtualClock()).controller.snapshot
        snapshot.receivers = list([bravo])
        let order = CastPresentation.homeOrder([], for: snapshot)

        snapshot.receivers = list([alpha, bravo])
        XCTAssertEqual(titles(snapshot, order: []), ["Alpha", "Bravo"], "控制器按名字排：新来的排到了前面")
        XCTAssertEqual(
            titles(snapshot, order: CastPresentation.homeOrder(order, for: snapshot)), ["Bravo", "Alpha"])
    }

    /// 投出第一帧以后，那一台成了上次用过的、控制器把它排到最前；屏幕上它还在原来的位置。
    func testTheCarJustCastToStaysWhereItWas() async {
        var snapshot = await DemoWorld(clock: VirtualClock()).controller.snapshot
        snapshot.receivers = list([alpha, bravo])
        let order = CastPresentation.homeOrder([], for: snapshot)

        snapshot.receivers = list([alpha, bravo], lastUsed: bravo)
        XCTAssertEqual(snapshot.receivers.rows.map(\.peer.name), ["Bravo", "Alpha"])
        XCTAssertEqual(
            titles(snapshot, order: CastPresentation.homeOrder(order, for: snapshot)), ["Alpha", "Bravo"])
    }

    func testCarsThatLeftDropOutAndTheOneBeingCastToKeepsItsPlace() async throws {
        let world = try await DemoWorld.freeze(at: .casting)
        var snapshot = await world.controller.snapshot
        let casting = try XCTUnwrap(snapshot.session?.peer)
        var both = snapshot.receivers
        both.apply(.appeared(alpha), from: Self.easyConn)
        snapshot.receivers = both
        let order = CastPresentation.homeOrder([], for: snapshot)
        XCTAssertEqual(order.count, 2)

        // 正在投的那台从列表里下去了（比如车机暂时没报到）：那一行照样在原位置，进度有地方说
        snapshot.receivers = list([alpha])
        let updated = CastPresentation.homeOrder(order, for: snapshot)
        XCTAssertEqual(Set(updated), Set([casting.id, alpha.id]))
        XCTAssertEqual(
            chinese.castHome(snapshot, receiverProtocol: Self.easyConn, order: updated).rows.map(\.id), order)

        // 都停了、它也不在了：拿掉
        snapshot.session = nil
        XCTAssertEqual(CastPresentation.homeOrder(updated, for: snapshot), [alpha.id])
    }

    /// 正在投一台时，别的车机「开始投屏」是灰的：先停那一台再开始这一台，免得一下点错就换掉正在投的。
    func testOtherCarsCannotStartWhileOneIsCasting() async throws {
        let world = try await DemoWorld.freeze(at: .casting)
        var snapshot = await world.controller.snapshot
        var both = snapshot.receivers
        both.apply(.appeared(alpha), from: Self.easyConn)
        snapshot.receivers = both
        let rows = chinese.castHome(snapshot, receiverProtocol: Self.easyConn).rows
        let other = try XCTUnwrap(rows.first { $0.title == "Alpha" })
        let live = try XCTUnwrap(rows.first { $0.state == .live })
        XCTAssertEqual(other.action, .start)
        XCTAssertFalse(other.canAct)
        XCTAssertEqual(other.subtitle, "未在投屏")
        XCTAssertEqual(live.action, .stop)
        XCTAssertTrue(live.canAct)

        snapshot.session = nil
        let idle = chinese.castHome(snapshot, receiverProtocol: Self.easyConn).rows
        XCTAssertTrue(idle.allSatisfy(\.canAct), "都没在投：每一台都能开始")
    }
}
