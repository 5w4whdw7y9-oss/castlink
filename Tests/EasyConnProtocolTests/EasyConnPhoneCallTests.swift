import CastLinkCore
import Foundation
import XCTest

@testable import EasyConnProtocol

/// 亿连蓝牙电话编解码。线格式：0x20080 = JSON{callType,number,name}。
final class EasyConnPhoneCallTests: XCTestCase {
    func testRoundTrip() throws {
        let info = EasyConnPhoneCall.CallInfo(
            callType: .dial, number: "+8613800138000", name: "张三")
        let decoded = try EasyConnPhoneCall.decode(EasyConnPhoneCall.encode(info))
        XCTAssertEqual(decoded, info)
    }

    func testIsJSONWithThreeKeys() throws {
        let body = EasyConnPhoneCall.encode(
            EasyConnPhoneCall.CallInfo(callType: .hangUp, number: "110", name: "警察"))
        let root = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(root.count, 3)
        XCTAssertEqual(root["callType"] as? Int, 1)
        XCTAssertEqual(root["number"] as? String, "110")
        XCTAssertEqual(root["name"] as? String, "警察")
    }

    func testCallTypeEnum() {
        XCTAssertEqual(EasyConnPhoneCall.CallType.dial.rawValue, 0)
        XCTAssertEqual(EasyConnPhoneCall.CallType.hangUp.rawValue, 1)
    }

    func testLenientDecode() throws {
        let body = Data(#"{"number":"123","callType":"bad"}"#.utf8)
        let decoded = try EasyConnPhoneCall.decode(body)
        XCTAssertEqual(decoded.number, "123")
        XCTAssertEqual(decoded.callType, 0)  // 类型不符降级
        XCTAssertEqual(decoded.name, "")
    }

    func testCommandId() {
        XCTAssertEqual(EasyConnPhoneCall.command, 0x0002_0080)
    }

    func testNonJSONThrows() {
        XCTAssertThrowsError(try EasyConnPhoneCall.decode(Data([0xAB])))
    }
}
