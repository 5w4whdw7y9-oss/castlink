import CastLinkCore
import Foundation
import XCTest

@testable import EasyConnProtocol

/// 车机能力信息（0x10010 JSON）的宽容解析。
final class EasyConnClientInfoTests: XCTestCase {

    func testParsesKnownFields() throws {
        let json = """
            {"HUID":"HU-1","HUName":"HeadUnit","uuid":"u-1","carBrand":"DemoBrand","carModel":"HeadUnit",
             "btName":"HeadUnit-BT","btAddress":"AA:BB:CC:DD:EE:FF","btPin":"0000",
             "screenType":1,"dpi":160,"sdkVersion":"1.2.3",
             "socketTimeoutPeriod":10,"socketTimeoutPeriodWifi":15,
             "supportHID":true,"supportScreenTouch":true,"supportMic":false,
             "supportSyncCorrectTime":false,"unknownFutureField":{"nested":1}}
            """
        let info = try EasyConnClientInfo.parse(Data(json.utf8))
        XCTAssertEqual(info.huid, "HU-1")
        XCTAssertEqual(info.huName, "HeadUnit")
        XCTAssertEqual(info.btAddress, "AA:BB:CC:DD:EE:FF")
        XCTAssertEqual(info.screenType, 1)
        XCTAssertEqual(info.dpi, 160)
        XCTAssertEqual(info.socketTimeoutPeriodWifi, 15)
        XCTAssertEqual(info.supportHID, true)
        XCTAssertEqual(info.supportMic, false)
        XCTAssertEqual(info.supportSyncCorrectTime, false, "车机说了「不要对时」和没说是两回事")
    }

    func testTolerantToMissingAndWrongTypes() throws {
        // 字段缺省/类型不符都按 nil 处理，不抛错。
        let info = try EasyConnClientInfo.parse(Data(#"{"HUID":7,"dpi":"high"}"#.utf8))
        XCTAssertNil(info.huid)
        XCTAssertNil(info.dpi)
        XCTAssertEqual(info, EasyConnClientInfo())
    }

    func testRejectsNonJSON() {
        XCTAssertThrowsError(try EasyConnClientInfo.parse(Data([0xFF, 0x00])))
        XCTAssertThrowsError(try EasyConnClientInfo.parse(Data("[1,2]".utf8)), "非字典抛错")
    }

    func testFuzzNeverCrashes() {
        var rng = SeededGenerator()
        for _ in 0..<1000 {
            let n = Int.random(in: 0...64, using: &rng)
            let data = Data((0..<n).map { _ in UInt8.random(in: 0...255, using: &rng) })
            _ = try? EasyConnClientInfo.parse(data)
        }
    }

    /// 会话里报的编号对着局域网上宣告的那个看一遍，只给结果。「abc」和它的摘要是公开的示例值。
    func testTheReportedIdentityIsCheckedAgainstTheAnnouncedOne() {
        typealias Check = EasyConnClientInfo.IdentityCheck
        let digest = "900150983cd24fb0d6963f7d28e17f72"
        var info = EasyConnClientInfo()
        XCTAssertEqual(info.identityCheck(against: digest), Check(verdict: .notReported))
        info.huid = ""
        XCTAssertEqual(info.identityCheck(against: digest), Check(verdict: .notReported), "空的算没报")
        info.huid = "abc"
        XCTAssertEqual(info.identityCheck(against: digest), Check(verdict: .same, reportedBytes: 3))
        XCTAssertEqual(info.identityCheck(against: nil), Check(verdict: .notAnnounced, reportedBytes: 3))
        XCTAssertEqual(info.identityCheck(against: ""), Check(verdict: .notAnnounced, reportedBytes: 3))
        XCTAssertEqual(
            info.identityCheck(against: digest.uppercased()),
            Check(
                verdict: .different, reportedBytes: 3, rawEqual: false, rawEqualIgnoringCase: false,
                digestEqualIgnoringCase: true), "只差大小写：不算一样，可看得出来")
        XCTAssertEqual(
            info.identityCheck(against: "abc"),
            Check(
                verdict: .different, reportedBytes: 3, rawEqual: true, rawEqualIgnoringCase: true,
                digestEqualIgnoringCase: false), "宣告的就是原文")
        XCTAssertEqual(
            info.identityCheck(against: "ABC"),
            Check(
                verdict: .different, reportedBytes: 3, rawEqual: false, rawEqualIgnoringCase: true,
                digestEqualIgnoringCase: false))
        XCTAssertEqual(
            info.identityCheck(against: "something-else"),
            Check(
                verdict: .different, reportedBytes: 3, rawEqual: false, rawEqualIgnoringCase: false,
                digestEqualIgnoringCase: false))
        info.huid = "车机"
        XCTAssertEqual(info.identityCheck(against: nil).reportedBytes, 6, "长度按字节数")
        XCTAssertEqual(Check.Verdict.notAnnounced.rawValue, "not_announced")
        XCTAssertEqual(Check.Verdict.notReported.rawValue, "not_reported")
    }
}
