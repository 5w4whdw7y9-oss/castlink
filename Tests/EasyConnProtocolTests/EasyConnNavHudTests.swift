import CastLinkCore
import Foundation
import XCTest

@testable import EasyConnProtocol

/// 亿连导航 HUD 编解码。线格式：
/// 0x20110 body = UTF-8 JSON，14 键（3 string + arriveTime:int64 + 10 int）。
final class EasyConnNavHudTests: XCTestCase {
    private func sample() -> NavHudInfo {
        NavHudInfo(
            status: 1, naviIcon: 3, carDirection: 180,
            currentRoad: "人民路", nextRoad: "中山大道",
            roadRemainingDistance: 320, roadRemainingTime: 45,
            destinationRemainingDistance: 12_600, destinationRemainingTime: 1_380,
            arriveTime: 1_733_300_000_000, arriveTimeZone: "GMT+8",
            cameraType: 2, cameraDistance: 150, cameraSpeed: 60)
    }

    func testRoundTrip() throws {
        let info = sample()
        let decoded = try EasyConnNavHud.decode(EasyConnNavHud.encode(info))
        XCTAssertEqual(decoded, info)
    }

    /// 断言 body 是带全部 14 键、类型正确的 JSON。
    func testIsJSONWithAllKeys() throws {
        let body = EasyConnNavHud.encode(sample())
        let root = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(root.count, 14)
        XCTAssertEqual(root["currentRoad"] as? String, "人民路")
        XCTAssertEqual(root["nextRoad"] as? String, "中山大道")
        XCTAssertEqual(root["arriveTimeZone"] as? String, "GMT+8")
        XCTAssertEqual(root["naviIcon"] as? Int, 3)
        XCTAssertEqual(root["status"] as? Int, 1)
        XCTAssertEqual(root["cameraSpeed"] as? Int, 60)
        XCTAssertEqual((root["arriveTime"] as? NSNumber)?.int64Value, 1_733_300_000_000)
    }

    /// arriveTime 为 64 位整数，支持 13 位毫秒时间戳（超 32 位）。
    func testArriveTimeLargeInt64() throws {
        let info = NavHudInfo(arriveTime: 1_733_300_000_000)
        let decoded = try EasyConnNavHud.decode(EasyConnNavHud.encode(info))
        XCTAssertEqual(decoded.arriveTime, 1_733_300_000_000)
    }

    /// 宽松解析：缺键/类型不符 → 降级默认（字符串→""、数值→0）。
    func testLenientDecode() throws {
        let body = Data(#"{"currentRoad":"A路","naviIcon":5,"carDirection":"bad"}"#.utf8)
        let decoded = try EasyConnNavHud.decode(body)
        XCTAssertEqual(decoded.currentRoad, "A路")
        XCTAssertEqual(decoded.naviIcon, 5)
        XCTAssertEqual(decoded.carDirection, 0)  // 字符串类型降级为 0
        XCTAssertEqual(decoded.nextRoad, "")
        XCTAssertEqual(decoded.status, 0)
    }

    func testCommandIds() {
        XCTAssertEqual(EasyConnNavHud.hudCommand, 0x0002_0110)
        XCTAssertEqual(EasyConnNavHud.enableDownloadCommand, 0x0001_0040)
        XCTAssertEqual(EasyConnNavHud.disableDownloadCommand, 0x0001_0050)
    }

    func testNonJSONThrows() {
        XCTAssertThrowsError(try EasyConnNavHud.decode(Data([0xFF, 0x00])))
    }
}
