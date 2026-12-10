import CastLinkCore
import Foundation
import XCTest

@testable import EasyConnProtocol

/// 亿连语音识别文本编解码。线格式：0x202E0 = JSON{htmlText,plainText,sequence,type}。
final class EasyConnVRTextTests: XCTestCase {
    func testRoundTrip() throws {
        let info = EasyConnVRText.Info(
            htmlText: "<b>导航</b>到公司", plainText: "导航到公司", sequence: 2, type: 1)
        let decoded = try EasyConnVRText.decode(EasyConnVRText.encode(info))
        XCTAssertEqual(decoded, info)
    }

    func testIsJSONWithFourKeys() throws {
        let body = EasyConnVRText.encode(
            EasyConnVRText.Info(htmlText: "h", plainText: "p", sequence: 9, type: 3))
        let root = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(root.count, 4)
        XCTAssertEqual(root["htmlText"] as? String, "h")
        XCTAssertEqual(root["plainText"] as? String, "p")
        XCTAssertEqual(root["sequence"] as? Int, 9)
        XCTAssertEqual(root["type"] as? Int, 3)
    }

    func testLenientDecode() throws {
        let body = Data(#"{"plainText":"仅纯文本","sequence":"x"}"#.utf8)
        let decoded = try EasyConnVRText.decode(body)
        XCTAssertEqual(decoded.plainText, "仅纯文本")
        XCTAssertEqual(decoded.htmlText, "")
        XCTAssertEqual(decoded.sequence, 0)  // 类型不符降级
        XCTAssertEqual(decoded.type, 0)
    }

    func testCommandId() {
        XCTAssertEqual(EasyConnVRText.command, 0x0002_02E0)
    }

    func testNonJSONThrows() {
        XCTAssertThrowsError(try EasyConnVRText.decode(Data([0x00, 0xFF])))
    }
}
