import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

@testable import CastLinkAppCore

/// 「扫描整个网段」找到的车机没有身份、认不出是哪一台：按接收端记的那几份（屏幕 DPI 和像素、
/// 有没有麦克风、自动连接按着不连）不认它——它查不到同一种协议里别的没有身份的接收端存的，在它身上记也记
/// 不进去。别的没有身份的（手填地址的、广播里不带标识的车机、车机浏览器）照旧同一种协议共用一份。
///
/// 这里只看各份存储；控制器开投时带不带、车机热点那一份分别在 `CastControllerScanTests`、`CarWiFiVaultTests`。
final class ScannedCarSettingsTests: XCTestCase {
    private let sink = SinkID("easyconn.reverse")
    private var scanned: DiscoveredPeer {
        DiscoveredPeer(id: "192.168.43.1:10930", name: "车机（192.168.43.1）", sinkID: sink, origin: .probed)
    }
    private var anotherScanned: DiscoveredPeer {
        DiscoveredPeer(id: "192.168.43.7:10930", name: "车机（192.168.43.7）", sinkID: sink, origin: .probed)
    }
    /// 手填地址的那一种：没有身份。
    private var typed: DiscoveredPeer {
        DiscoveredPeer(id: "192.168.43.9:10930", name: "192.168.43.9:10930", sinkID: sink)
    }
    private var known: DiscoveredPeer {
        DiscoveredPeer(id: "192.168.43.1:10930", name: "车机", sinkID: sink, identity: "HU-0001")
    }

    func testACarFoundByScanningHasAKeyOfItsOwnThatNothingIsKeptUnder() {
        XCTAssertEqual(ReceiverInterfaceSize.key(for: typed), "easyconn.reverse|", "没有身份的同一种协议共用一份")
        XCTAssertEqual(ReceiverInterfaceSize.key(for: known), "easyconn.reverse|HU-0001")
        let own = ReceiverInterfaceSize.key(for: scanned)
        XCTAssertEqual(own, "easyconn.reverse|(scanned)")
        XCTAssertEqual(ReceiverInterfaceSize.key(for: anotherScanned), own, "扫描到的都是这一把：反正什么都不存")
        XCTAssertFalse(ReceiverInterfaceSize.isKept(key: own))
        XCTAssertFalse(ReceiverInterfaceSize.isKept(scanned))
        let heard = DiscoveredPeer(id: "bluetooth", name: "车机", sinkID: sink, origin: .bluetooth)
        for kept in [typed, known, heard] {
            XCTAssertTrue(ReceiverInterfaceSize.isKept(kept), "\(kept.origin)")
            XCTAssertTrue(ReceiverInterfaceSize.isKept(key: ReceiverInterfaceSize.key(for: kept)))
        }
        XCTAssertTrue(ReceiverInterfaceSize.isKept(key: "browser.receiver|"), "车机浏览器靠空身份的那一份，照旧")
        XCTAssertTrue(ReceiverKeyShape.isPlausible(own))
    }

    func testTheScreenSettingsOfOtherCarsAreNotReadForItNorWrittenByIt() {
        let store = InterfaceSizeStore(store: InMemoryKeyValueStore())
        XCTAssertTrue(store.setChoice(.dotsPerInch(160), for: typed))
        XCTAssertTrue(store.rememberPixels(width: 1920, height: 720, of: typed))
        let before = store.all()

        XCTAssertNil(store.choice(for: scanned), "别的车机配的不拿给它")
        XCTAssertNil(store.pixels(of: scanned))
        XCTAssertFalse(store.setChoice(.dotsPerInch(202), for: scanned), "在它身上配：不记")
        XCTAssertFalse(store.rememberPixels(width: 1280, height: 480, of: scanned))
        XCTAssertNil(store.choice(for: scanned))
        XCTAssertEqual(store.all(), before, "共用的那一份原样，也没有多出一份")
        XCTAssertEqual(store.receivers(), ["easyconn.reverse|"])
    }

    func testWhetherOtherCarsHaveAMicrophoneIsNotReadForItNorWrittenByIt() {
        let store = ReceiverMicrophoneStore(store: InMemoryKeyValueStore())
        XCTAssertTrue(store.remember(false, of: typed))

        XCTAssertNil(store.hasMicrophone(scanned), "别的车机说的不算它的")
        XCTAssertFalse(store.remember(true, of: scanned))
        XCTAssertNil(store.hasMicrophone(scanned))
        XCTAssertEqual(store.hasMicrophone(typed), false, "共用的那一份原样")
    }

    func testItIsNeverHeldBackFromConnectingAutomatically() {
        var holdOffs = AutoConnectHoldOffs()
        let own = ReceiverInterfaceSize.key(for: scanned)
        holdOffs.hold(own, why: .wifiNameMismatch)
        XCTAssertNil(holdOffs.why(for: own))
        XCTAssertEqual(holdOffs.all(), [:], "扫描到的车机不按：它名下什么都不记，也从不自动连")

        holdOffs.hold(ReceiverInterfaceSize.key(for: typed), why: .wifiNameMismatch)
        XCTAssertNil(holdOffs.why(for: own), "别的车机按着的不算它的")
        XCTAssertEqual(holdOffs.all().keys.sorted(), ["easyconn.reverse|"])
    }
}
