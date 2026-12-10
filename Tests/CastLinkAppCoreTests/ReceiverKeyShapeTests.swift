import CastLinkAppCore
import XCTest

final class ReceiverKeyShapeTests: XCTestCase {
    func testKeysTheProductMakesPass() {
        let keys = [
            ReceiverInterfaceSize.key(
                sinkID: "easyconn.reverse", identity: "0123456789abcdef0123456789abcdef"),
            ReceiverInterfaceSize.key(sinkID: "browser.receiver", identity: nil),
            ReceiverInterfaceSize.key(sinkID: "carplay.same-device", identity: "AA:BB:CC:DD:EE:FF"),
            ReceiverInterfaceSize.key(sinkID: "easyconn.reverse", identity: "HU-0001|more"),
        ]
        for key in keys {
            XCTAssertTrue(ReceiverKeyShape.isPlausible(key), key)
        }
    }

    /// 脚本里把带引号的键放进没加引号的变量，引号会原样传到 App 里。
    func testQuotesThatTheShellDidNotStripAreRefused() {
        XCTAssertFalse(ReceiverKeyShape.isPlausible("'easyconn.reverse|0123'"))
        XCTAssertFalse(ReceiverKeyShape.isPlausible("\"easyconn.reverse|0123\""))
        XCTAssertFalse(ReceiverKeyShape.isPlausible("easyconn.reverse|0123'"))
        XCTAssertFalse(ReceiverKeyShape.isPlausible("easyconn.reverse|`0123`"))
    }

    func testKeysWithoutTheBarOrWithoutTheKindAreRefused() {
        XCTAssertFalse(ReceiverKeyShape.isPlausible(""))
        XCTAssertFalse(ReceiverKeyShape.isPlausible("easyconn.reverse"))
        XCTAssertFalse(ReceiverKeyShape.isPlausible("|0123"))
        XCTAssertFalse(ReceiverKeyShape.isPlausible("-CastLinkWiFiName"))
        XCTAssertFalse(ReceiverKeyShape.isPlausible("easyconn reverse|0123"))
        XCTAssertFalse(ReceiverKeyShape.isPlausible("亿连|0123"))
    }

    func testWhitespaceAndControlCharactersAreRefused() {
        XCTAssertFalse(ReceiverKeyShape.isPlausible("easyconn.reverse|01 23"))
        XCTAssertFalse(ReceiverKeyShape.isPlausible("easyconn.reverse|0123\n"))
        XCTAssertFalse(ReceiverKeyShape.isPlausible("easyconn.reverse|0123\u{0}"))
        XCTAssertFalse(ReceiverKeyShape.isPlausible("easyconn.reverse|0123\u{3000}"))
    }

    func testTheLengthLimitIsInBytes() {
        let head = "easyconn.reverse|"
        let fits = head + String(repeating: "a", count: ReceiverKeyShape.maximumBytes - head.utf8.count)
        XCTAssertTrue(ReceiverKeyShape.isPlausible(fits))
        XCTAssertFalse(ReceiverKeyShape.isPlausible(fits + "a"))
        XCTAssertFalse(ReceiverKeyShape.isPlausible(head + String(repeating: "车", count: 80)))
    }
}
