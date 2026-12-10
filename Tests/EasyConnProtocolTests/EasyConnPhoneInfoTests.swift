import Foundation
import XCTest

@testable import EasyConnProtocol

/// 握手里手机报自己情况的那段 JSON（`0x10011`）：发的是我们见过的一版车机用得上的那一组键。
final class EasyConnPhoneInfoTests: XCTestCase {
    private func object(_ body: Data) throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [String: Any])
    }

    /// 什么都不给：只有固定的那几项，逐字节定死。`token` 是整数 0，两个开关是 JSON 布尔值，
    /// `versionCode` 是整数——类型不对时对端会当成没给。
    func testWithNothingGivenTheBodyIsTheFixedKeysByteForByte() {
        XCTAssertEqual(
            String(decoding: EasyConnPhoneInfo().handshakeBody(requestsMirrorRebuild: false), as: UTF8.self),
            #"{"phoneBrand":"Apple","phoneModel":"iPhone","phoneOs":"iOS","pxcVersion":"1.0.2","#
                + #""supportFunction":0,"supportH264IFrame":true,"supportSyncCorrectTime":false,"#
                + #""token":0,"versionCode":0}"#)
    }

    /// 给了的几项落在车机读的键名上：标识是 `phoneUUID`，包名是 `package`（不是 `packageName`）。
    func testWhatIsGivenGoesUnderTheKeysTheCarReads() throws {
        let info = EasyConnPhoneInfo(
            identifier: "A1B2", brand: "牌子", model: "型号", system: "系统", systemVersion: "26.0",
            package: "org.castlink.app", versionCode: 1207)
        let sent = try object(info.handshakeBody(requestsMirrorRebuild: false))
        XCTAssertEqual(sent["phoneUUID"] as? String, "A1B2")
        XCTAssertEqual(sent["phoneBrand"] as? String, "牌子")
        XCTAssertEqual(sent["phoneModel"] as? String, "型号")
        XCTAssertEqual(sent["phoneOs"] as? String, "系统")
        XCTAssertEqual(sent["phoneOsVersion"] as? String, "26.0")
        XCTAssertEqual(sent["package"] as? String, "org.castlink.app")
        XCTAssertEqual(sent["versionCode"] as? Int, 1207)
        XCTAssertEqual(sent.count, 12)
        for unread in ["phoneType", "phoneName", "packageName"] {
            XCTAssertNil(sent[unread], "\(unread) 不在本条握手报文发送的键集合内")
        }
    }

    /// 没给、或者给了空串的，不报（车机那头保持空）；构建号总是报。
    func testEmptyValuesAreLeftOutButTheBuildNumberAlwaysGoes() throws {
        let info = EasyConnPhoneInfo(identifier: "", systemVersion: "", package: "")
        let sent = try object(info.handshakeBody(requestsMirrorRebuild: false))
        XCTAssertNil(sent["phoneUUID"])
        XCTAssertNil(sent["phoneOsVersion"])
        XCTAssertNil(sent["package"])
        XCTAssertEqual(sent["versionCode"] as? Int, 0)
        XCTAssertEqual(sent.count, 9)
    }

    /// 「画面的口断了只重建画面」要了才声明，声明的是 JSON 的真值。
    func testTheMirrorRebuildRequestIsDeclaredOnlyWhenAsked() throws {
        let asked = EasyConnPhoneInfo().handshakeBody(requestsMirrorRebuild: true)
        XCTAssertTrue(String(decoding: asked, as: UTF8.self).contains(#""mirrorRequestReconnect":true"#))
        let plain = try object(EasyConnPhoneInfo().handshakeBody(requestsMirrorRebuild: false))
        XCTAssertNil(plain["mirrorRequestReconnect"])
    }

    /// `token` 恒为 0（非零 token 会导致首帧解码异常、黑屏）：不管别的给了什么，它都是 0。
    func testTheVideoTokenIsAlwaysZero() throws {
        let info = EasyConnPhoneInfo(identifier: "X", systemVersion: "1", package: "p", versionCode: 9)
        for rebuild in [true, false] {
            let sent = try object(info.handshakeBody(requestsMirrorRebuild: rebuild))
            XCTAssertEqual(sent["token"] as? Int, 0)
            XCTAssertEqual(sent["supportFunction"] as? Int, 0)
        }
    }
}
