import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

/// 「这一台再出现时不自动连」里说得出确定原因的那两种，记法（`AutoConnectHoldOffs`；只在内存里）。
final class AutoConnectHoldOffsTests: XCTestCase {
    func testAHoldStaysUntilItIsReleasedAndReleasingOneLeavesTheOthers() {
        var holdOffs = AutoConnectHoldOffs()
        XCTAssertNil(holdOffs.why(for: "car"))

        holdOffs.hold("car", why: .wifiNameMismatch)
        holdOffs.hold("bench", why: .receiverNotActivated)
        XCTAssertEqual(holdOffs.why(for: "car"), .wifiNameMismatch)
        XCTAssertEqual(holdOffs.why(for: "bench"), .receiverNotActivated)
        XCTAssertNil(holdOffs.why(for: "another"))
        XCTAssertEqual(holdOffs.all(), ["car": .wifiNameMismatch, "bench": .receiverNotActivated])

        XCTAssertTrue(holdOffs.release("car"))
        XCTAssertNil(holdOffs.why(for: "car"))
        XCTAssertEqual(holdOffs.why(for: "bench"), .receiverNotActivated, "只放开那一台")
        XCTAssertFalse(holdOffs.release("car"), "本来就没按着")
    }

    func testHoldingAgainReplacesTheReasonAndReleasingAllLeavesNothing() {
        var holdOffs = AutoConnectHoldOffs()
        holdOffs.hold("car", why: .wifiNameMismatch)
        holdOffs.hold("car", why: .receiverNotActivated)
        XCTAssertEqual(holdOffs.why(for: "car"), .receiverNotActivated)
        XCTAssertEqual(holdOffs.all().count, 1)

        holdOffs.hold("bench", why: .wifiNameMismatch)
        holdOffs.releaseAll()
        XCTAssertEqual(holdOffs.all(), [:], "App 从后台回到前台：全放开")
        XCTAssertFalse(holdOffs.release("car"))
    }

    /// 不存盘：新的一份里什么都没有（重新打开 App 之后照常自动连）。
    func testANewOneHoldsNothing() {
        var holdOffs = AutoConnectHoldOffs()
        holdOffs.hold("car", why: .wifiNameMismatch)
        XCTAssertEqual(AutoConnectHoldOffs().all(), [:])
    }

    /// 只有这两种失败原因进得来。别的「没开始成」可能只是一时的，不拿到界面上说成「为什么没有自动连」——
    /// 「密码多半不对」也在其中：名称密码都对、系统这一次就是没来连的也落在那一种里。
    func testOnlyTheTwoReasonsThatAreCertainAreKept() {
        let kept = CastFailure.Reason.allCases.filter { AutoConnectHoldOffs.Why($0) != nil }
        XCTAssertEqual(Set(kept), [.wifiNameMismatch, .receiverNotActivated])
        XCTAssertNil(AutoConnectHoldOffs.Why(.wifiCredentialsFailed))
        XCTAssertEqual(AutoConnectHoldOffs.Why.allCases.count, 2)
    }

    /// 蓝牙上听到、还没在网络上找到的那一台暂定的接收端：以哪一种原因失败都不记——列表里永远不会有它，它的键
    /// 还和同一种协议里别的没有身份的接收端是同一个。在网络上找到的、配置里写定的照两种原因记。
    func testNothingIsKeptForTheProvisionalReceiverHeardOverBluetooth() {
        let sink = SinkID("easyconn.reverse")
        let heard = DiscoveredPeer(id: "bluetooth", name: "车机", sinkID: sink, origin: .bluetooth)
        let found = DiscoveredPeer(id: "10.0.0.5:10930", name: "车机", sinkID: sink, identity: "HU-1")
        for reason in CastFailure.Reason.allCases {
            XCTAssertNil(AutoConnectHoldOffs.Why(reason, failingOn: heard), "\(reason)")
            XCTAssertEqual(
                AutoConnectHoldOffs.Why(reason, failingOn: found), AutoConnectHoldOffs.Why(reason),
                "\(reason)")
        }
        XCTAssertEqual(AutoConnectHoldOffs.Why(.wifiNameMismatch, failingOn: found), .wifiNameMismatch)
    }
}
