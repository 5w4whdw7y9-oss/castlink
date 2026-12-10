import CastLinkCore
import Foundation
import XCTest

@testable import EasyConnProtocol

/// 亿连文字输入 IME 编解码。线格式：
/// 开始 0x202C0 = JSON（6 键）；文本 0x20300 = 裸 UTF-8；选区 = JSON{start,stop}。
final class EasyConnInputTests: XCTestCase {
    func testStartRoundTrip() throws {
        let info = EasyConnInput.FieldInfo(
            inputType: 1, imeOptions: 6, rawText: "初始文本",
            minLines: 1, maxLines: 3, maxLength: 140)
        let decoded = try EasyConnInput.decodeStart(EasyConnInput.encodeStart(info))
        XCTAssertEqual(decoded, info)
    }

    func testStartIsJSONWithSixKeys() throws {
        let body = EasyConnInput.encodeStart(
            EasyConnInput.FieldInfo(inputType: 2, imeOptions: 5, rawText: "q", maxLength: 10))
        let root = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(root.count, 6)
        XCTAssertEqual(root["inputType"] as? Int, 2)
        XCTAssertEqual(root["imeOptions"] as? Int, 5)
        XCTAssertEqual(root["rawText"] as? String, "q")
        XCTAssertEqual(root["maxLength"] as? Int, 10)
    }

    func testStartLenientDecode() throws {
        let body = Data(#"{"rawText":"仅文本","inputType":"bad"}"#.utf8)
        let decoded = try EasyConnInput.decodeStart(body)
        XCTAssertEqual(decoded.rawText, "仅文本")
        XCTAssertEqual(decoded.inputType, 0)  // 类型不符降级
        XCTAssertEqual(decoded.maxLength, 0)
    }

    /// inputText 是裸 UTF-8 文本（无 JSON、无长度前缀），含多字节/空串。
    func testTextIsRawUTF8() {
        XCTAssertEqual(EasyConnInput.encodeText("héllo 世界"), Data("héllo 世界".utf8))
        XCTAssertEqual(EasyConnInput.decodeText(Data("中文".utf8)), "中文")
        XCTAssertEqual(EasyConnInput.decodeText(Data()), "")
    }

    func testSelectionRoundTrip() throws {
        let body = EasyConnInput.encodeSelection(start: 3, stop: 7)
        let root = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(root["start"] as? Int, 3)
        XCTAssertEqual(root["stop"] as? Int, 7)
        let decoded = try EasyConnInput.decodeSelection(body)
        XCTAssertEqual(decoded.start, 3)
        XCTAssertEqual(decoded.stop, 7)
    }

    func testCommandIds() {
        XCTAssertEqual(EasyConnInput.startCommand, 0x0002_02C0)
        XCTAssertEqual(EasyConnInput.cancelCommand, 0x0002_02D0)
        XCTAssertEqual(EasyConnInput.textCommand, 0x0002_0300)
        XCTAssertEqual(EasyConnInput.selectionCommand, 0x7000_0030)
    }

    func testStartNonJSONThrows() {
        XCTAssertThrowsError(try EasyConnInput.decodeStart(Data([0xFF])))
    }
}
