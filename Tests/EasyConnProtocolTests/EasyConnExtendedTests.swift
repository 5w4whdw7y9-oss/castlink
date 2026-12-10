import CastLinkCore
import Foundation
import XCTest

@testable import EasyConnProtocol

/// 扩展协议信封（0x10600，16 字节头 + 载荷）。
final class EasyConnExtendedTests: XCTestCase {

    func testRoundTrip() throws {
        let envelope = EasyConnExtended.Envelope(
            subcommand: EasyConnButton.command, channel: 2, request: 1, response: 0,
            payload: Data("{\"code\":4160,\"type\":2}".utf8))
        let parsed = try EasyConnExtended.parse(EasyConnExtended.encode(envelope))
        XCTAssertEqual(parsed, envelope)
        XCTAssertTrue(parsed.isRequest)
    }

    func testResponseDirection() throws {
        let envelope = EasyConnExtended.Envelope(
            subcommand: 0x10350, response: 1, payload: Data())
        XCTAssertFalse(try EasyConnExtended.parse(EasyConnExtended.encode(envelope)).isRequest)
    }

    func testRejectsShortHeader() {
        XCTAssertThrowsError(try EasyConnExtended.parse(Data(count: 15)))
    }

    // MARK: - 车机的「对时」数据

    private func timeSync(_ text: String, header: Data? = nil) -> Data {
        let head =
            header
            ?? EasyConnExtended.encode(
                EasyConnExtended.Envelope(subcommand: 0xFFFF_FFFE, channel: 10001, request: 3, response: 0))
        return head + Data(text.utf8)
    }

    /// 正好 45 字节、头后面是 `20YY-MM-DD HH:MM:SS.nnnnnnnnn`：是对时。头里写什么不看。
    func testThe45ByteTimestampPacketIsRecognisedWhateverItsHeaderSays() {
        XCTAssertEqual(EasyConnExtended.timeSyncLength, 45)
        XCTAssertTrue(EasyConnExtended.isTimeSync(timeSync("2027-01-15 08:00:00.123456789")))
        XCTAssertTrue(EasyConnExtended.isTimeSync(timeSync("2099-01-31 00:00:59.000000000")))
        XCTAssertTrue(
            EasyConnExtended.isTimeSync(
                timeSync("2027-01-15 08:00:00.123456789", header: Data(repeating: 0xFF, count: 16))))
    }

    /// 长度差一个字节、年份不以 20 开头、哪一位不是数字、哪个分隔符不对：都不是。
    func testAnythingElseIsNotATimeSync() {
        let good = "2027-01-15 08:00:00.123456789"
        XCTAssertFalse(EasyConnExtended.isTimeSync(Data()))
        XCTAssertFalse(EasyConnExtended.isTimeSync(Data(timeSync(good).dropLast())))
        XCTAssertFalse(EasyConnExtended.isTimeSync(timeSync(good) + Data([0x30])))
        XCTAssertFalse(EasyConnExtended.isTimeSync(timeSync("1999-01-15 08:00:00.123456789")))
        XCTAssertFalse(EasyConnExtended.isTimeSync(timeSync("2126-01-15 08:00:00.123456789")))
        // 每一位逐个弄坏：数字位换成字母，分隔符换成别的。
        for index in good.indices {
            var broken = good
            let wrong: Character = good[index].isNumber ? "x" : "_"
            broken.replaceSubrange(index...index, with: String(wrong))
            XCTAssertFalse(EasyConnExtended.isTimeSync(timeSync(broken)), "弄坏之后：\(broken)")
        }
    }

    func testFuzzNeverCrashes() {
        var rng = SeededGenerator()
        for _ in 0..<1000 {
            let n = Int.random(in: 0...48, using: &rng)
            let bytes = Data((0..<n).map { _ in UInt8.random(in: 0...255, using: &rng) })
            _ = try? EasyConnExtended.parse(bytes)
            _ = EasyConnExtended.isTimeSync(bytes)
        }
    }
}
