import CastLinkCore
import Foundation
import XCTest

@testable import EasyConnProtocol

/// 亿连车麦上行编解码。线格式：
/// 开始 0x200F0 body=JSON{sampleRate,channel,format}；上行音频 0x10060 裸 PCM；停止 0x20100。
final class EasyConnMicUplinkTests: XCTestCase {
    func testStartConfigRoundTrip() throws {
        let config = EasyConnMicUplink.StartConfig(sampleRate: 16000, channel: .mono, format: .s16le)
        let decoded = try EasyConnMicUplink.decodeStartConfig(
            EasyConnMicUplink.encodeStartConfig(config))
        XCTAssertEqual(decoded, config)
        XCTAssertEqual(decoded.sampleRate, 16000)
        XCTAssertEqual(decoded.channel, 1)
        XCTAssertEqual(decoded.format, 3)
    }

    /// body 必须是带那三个 int 键的 JSON。
    func testStartConfigIsJSONWithThreeIntKeys() throws {
        let body = EasyConnMicUplink.encodeStartConfig(
            EasyConnMicUplink.StartConfig(sampleRate: 48000, channel: .stereo, format: .s16le))
        let root = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(root["sampleRate"] as? Int, 48000)
        XCTAssertEqual(root["channel"] as? Int, 2)
        XCTAssertEqual(root["format"] as? Int, 3)
        XCTAssertEqual(root.count, 3, "只应有三个键")
    }

    func testEnumRawValuesMatchWireValues() {
        XCTAssertEqual(EasyConnMicUplink.Channel.mono.rawValue, 1)
        XCTAssertEqual(EasyConnMicUplink.Channel.stereo.rawValue, 2)
        XCTAssertEqual(EasyConnMicUplink.Format.s16le.rawValue, 3)
        XCTAssertEqual(EasyConnMicUplink.Format.u8.rawValue, 0)
        XCTAssertEqual(EasyConnMicUplink.Format.s16be.rawValue, 5)
    }

    func testCommandIds() {
        XCTAssertEqual(EasyConnMicUplink.startCommand, 0x0002_00F0)
        XCTAssertEqual(EasyConnMicUplink.startReplyCommand, 0x0002_00F1)
        XCTAssertEqual(EasyConnMicUplink.stopCommand, 0x0002_0100)
        XCTAssertEqual(EasyConnMicUplink.stopReplyCommand, 0x0002_0101)
        XCTAssertEqual(EasyConnMicUplink.audioDataCommand, 0x0001_0060)
    }

    /// 镜像车机：三键缺一即非法（不启动录音）。
    func testMissingKeyThrows() {
        let body = Data(#"{"sampleRate":16000,"channel":1}"#.utf8)
        XCTAssertThrowsError(try EasyConnMicUplink.decodeStartConfig(body))
    }

    func testWrongTypeThrows() {
        let body = Data(#"{"sampleRate":"x","channel":1,"format":3}"#.utf8)
        XCTAssertThrowsError(try EasyConnMicUplink.decodeStartConfig(body))
    }

    func testNonJSONThrows() {
        XCTAssertThrowsError(try EasyConnMicUplink.decodeStartConfig(Data([1, 2, 3])))
    }
}
