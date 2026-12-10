import CastLinkCore
import Foundation
import XCTest

@testable import EasyConnProtocol

final class EasyConnAudioTests: XCTestCase {

    func testStartRoundTrip() throws {
        for type in EasyConnAudio.AudioType.allCases {
            let config = EasyConnAudio.StartConfig(
                type: type, sampleRate: 48000, channel: 2, format: 3)
            let body = EasyConnAudio.encodeStart(config)
            XCTAssertEqual(try EasyConnAudio.parseStart(body), config)
        }
    }

    func testEncodeStartFieldOrder() {
        let config = EasyConnAudio.StartConfig(type: .music, sampleRate: 44100, channel: 2, format: 1)
        let text = String(decoding: EasyConnAudio.encodeStart(config), as: UTF8.self)
        XCTAssertEqual(text, "{\"type\":4,\"sampleRate\":44100,\"channel\":2,\"format\":1}")
    }

    func testParseRealisticPayload() throws {
        let body = Data("{\"type\":1,\"sampleRate\":16000,\"channel\":1,\"format\":2}".utf8)
        let config = try EasyConnAudio.parseStart(body)
        XCTAssertEqual(config.type, .tts)
        XCTAssertEqual(config.sampleRate, 16000)
        XCTAssertEqual(config.channel, 1)
    }

    func testParseToleratesWhitespaceAndReorder() throws {
        let body = Data("{ \"channel\":2, \"type\":4, \"format\":0, \"sampleRate\":48000 }".utf8)
        XCTAssertEqual(try EasyConnAudio.parseStart(body).type, .music)
    }

    func testParseRejectsBadJSON() {
        XCTAssertThrowsError(try EasyConnAudio.parseStart(Data("not json".utf8)))
        XCTAssertThrowsError(try EasyConnAudio.parseStart(Data()))
    }

    func testParseRejectsMissingField() {
        let body = Data("{\"type\":4,\"sampleRate\":48000,\"channel\":2}".utf8)
        XCTAssertThrowsError(try EasyConnAudio.parseStart(body))
    }

    func testParseRejectsBadEnum() {
        let body = Data("{\"type\":9,\"sampleRate\":48000,\"channel\":2,\"format\":1}".utf8)
        XCTAssertThrowsError(try EasyConnAudio.parseStart(body))
    }

    func testParseRejectsOutOfRange() {
        let lowRate = Data("{\"type\":4,\"sampleRate\":100,\"channel\":2,\"format\":1}".utf8)
        XCTAssertThrowsError(try EasyConnAudio.parseStart(lowRate))
        let badChannel = Data("{\"type\":4,\"sampleRate\":48000,\"channel\":0,\"format\":1}".utf8)
        XCTAssertThrowsError(try EasyConnAudio.parseStart(badChannel))
    }

    func testDataCommandFamily() {
        // (cmd - 0x60000000) >> 4 ∈ 0..3 映射为音频类型 1..4。
        XCTAssertEqual(EasyConnAudio.dataCommand(for: .tts), 0x6000_0000)
        XCTAssertEqual(EasyConnAudio.dataCommand(for: .vr), 0x6000_0010)
        XCTAssertEqual(EasyConnAudio.dataCommand(for: .talkie), 0x6000_0020)
        XCTAssertEqual(EasyConnAudio.dataCommand(for: .music), 0x6000_0030)
        for type in EasyConnAudio.AudioType.allCases {
            XCTAssertEqual(
                EasyConnAudio.audioType(forDataCommand: EasyConnAudio.dataCommand(for: type)), type)
        }
        XCTAssertNil(EasyConnAudio.audioType(forDataCommand: 0x6000_0040), "0x40 不在族内")
        XCTAssertNil(EasyConnAudio.audioType(forDataCommand: 0x6000_0001), "低 4 位非零不在族内")
        XCTAssertNil(EasyConnAudio.audioType(forDataCommand: 0x0002_0090))
    }

    func testFuzzNeverCrashes() {
        var rng = SeededGenerator()
        for _ in 0..<2000 {
            let n = Int.random(in: 0...48, using: &rng)
            let data = Data((0..<n).map { _ in UInt8.random(in: 0...255, using: &rng) })
            _ = try? EasyConnAudio.parseStart(data)
        }
    }

    /// `0x10020` 里的五项：布尔值、0 / 1 都认；没有的、别的类型、别的数是 nil；不是 JSON 对象全是 nil。
    func testTheCarsAudioRoutingIsReadLeniently() {
        func routing(_ json: String) -> EasyConnAudio.Routing { EasyConnAudio.Routing(Data(json.utf8)) }
        let full = routing(#"{"autoChangeToBT":true,"music":false,"talkie":1,"tts":0,"vr":true,"extra":7}"#)
        XCTAssertEqual(
            [full.tts, full.vr, full.talkie, full.music, full.autoChangeToBT],
            [false, true, true, false, true])
        let partial = routing(#"{"music":"yes","tts":2,"vr":null}"#)
        XCTAssertEqual(
            [partial.tts, partial.vr, partial.talkie, partial.music, partial.autoChangeToBT],
            [nil, nil, nil, nil, nil])
        for json in ["", "[]", "not json", "{"] {
            XCTAssertEqual(routing(json), routing("{}"), json)
        }
        XCTAssertEqual(
            full.noteFields.map { "\($0.key)=\($0.value)" },
            ["tts=0", "vr=1", "talkie=1", "music=0", "autoChangeToBT=1"])
        XCTAssertEqual(
            routing("{}").noteFields.map { "\($0.key)=\($0.value)" },
            ["tts=-", "vr=-", "talkie=-", "music=-", "autoChangeToBT=-"])
    }

    func testAcquireBluetoothCommandAndPayloadRoundTrip() {
        XCTAssertEqual(EasyConnAudio.acquireBluetoothCommand, 0x0002_0210)
        XCTAssertEqual(EasyConnAudio.acquireBluetoothReply, 0x0002_0211)
        let defaultBody = EasyConnAudio.encodeAcquireBluetooth()
        XCTAssertEqual(String(decoding: defaultBody, as: UTF8.self), #"{"sendPlayEvent":false}"#)
        XCTAssertEqual(EasyConnAudio.parseAcquireBluetooth(defaultBody), false)
        let playBody = EasyConnAudio.encodeAcquireBluetooth(sendPlayEvent: true)
        XCTAssertEqual(String(decoding: playBody, as: UTF8.self), #"{"sendPlayEvent":true}"#)
        XCTAssertEqual(EasyConnAudio.parseAcquireBluetooth(playBody), true)
        XCTAssertEqual(EasyConnAudio.parseAcquireBluetooth(Data(#"{"sendPlayEvent":0}"#.utf8)), false)
        XCTAssertEqual(EasyConnAudio.parseAcquireBluetooth(Data(#"{"sendPlayEvent":1}"#.utf8)), true)
        XCTAssertNil(EasyConnAudio.parseAcquireBluetooth(Data(#"{"sendPlayEvent":2}"#.utf8)))
        XCTAssertNil(EasyConnAudio.parseAcquireBluetooth(Data(#"{"sendPlayEvent":"false"}"#.utf8)))
        XCTAssertNil(EasyConnAudio.parseAcquireBluetooth(Data("{}".utf8)))
        XCTAssertNil(EasyConnAudio.parseAcquireBluetooth(Data("not json".utf8)))
    }
}
