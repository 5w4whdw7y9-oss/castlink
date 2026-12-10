import CastLinkCore
import Foundation
import XCTest

@testable import EasyConnProtocol

/// 车机实体按键（0x10350 JSON）解析与映射。
final class EasyConnButtonTests: XCTestCase {

    private func body(code: Int, type: Int, channel: Int? = nil) -> Data {
        var json = "{\"code\":\(code),\"type\":\(type)"
        if let channel { json += ",\"channel\":\(channel)" }
        json += "}"
        return Data(json.utf8)
    }

    func testParse() throws {
        let event = try EasyConnButton.parse(body(code: 4359, type: 2, channel: 1))
        XCTAssertEqual(event.code, 4359)
        XCTAssertEqual(event.type, .click)
        XCTAssertEqual(event.channel, 1)
        XCTAssertNil(try EasyConnButton.parse(body(code: 4224, type: 0)).channel)
    }

    func testParseRejectsBadInput() {
        XCTAssertThrowsError(try EasyConnButton.parse(Data("{}".utf8)))
        XCTAssertThrowsError(try EasyConnButton.parse(body(code: 1, type: 9)), "type 越界")
        XCTAssertThrowsError(try EasyConnButton.parse(Data([0xFF])))
    }

    func testMappingTable() {
        func mapped(_ code: Int, _ type: EasyConnButton.EventType = .click) -> InputEvent? {
            EasyConnButton.inputEvent(
                from: EasyConnButton.Event(code: code, type: type, channel: nil))
        }
        XCTAssertEqual(mapped(4353), .rotary(RotaryEvent(.stepCCW)))
        XCTAssertEqual(mapped(4354), .rotary(RotaryEvent(.stepCW)))
        XCTAssertEqual(mapped(4359), .rotary(RotaryEvent(.press)))
        XCTAssertEqual(mapped(4355), .key(KeyEvent(.left)))
        XCTAssertEqual(mapped(4358), .key(KeyEvent(.down)))
        XCTAssertEqual(mapped(4224), .key(KeyEvent(.back)))
        XCTAssertEqual(mapped(4160), .key(KeyEvent(.play)))
        XCTAssertEqual(mapped(4163), .key(KeyEvent(.pause)))
        XCTAssertEqual(mapped(4164), .key(KeyEvent(.stop)))
        XCTAssertEqual(mapped(4167), .key(KeyEvent(.playPause)))
        XCTAssertEqual(mapped(4161), .key(KeyEvent(.next)))
        XCTAssertEqual(mapped(4176), .key(KeyEvent(.volumeUp)))
        XCTAssertEqual(mapped(4144), .siri(SiriEvent(.invoke)))
        XCTAssertEqual(mapped(4608), .key(KeyEvent(.menu)))
        XCTAssertEqual(mapped(4609), .key(KeyEvent(.home)))
        XCTAssertEqual(mapped(4610), .key(KeyEvent(.back)))
        XCTAssertNil(mapped(4128), "导航键无统一语义")
        XCTAssertNil(mapped(4359, .up), "UP 不触发")
        XCTAssertNotNil(mapped(4359, .longPress), "长按触发")
    }

    /// 只认点按和长按：按下、抬起、双击都不触发。车机按一次键依次发「按下、抬起、点按」的话，只触发一遍。
    func testOnlyClickAndLongPressTrigger() {
        func mapped(_ type: EasyConnButton.EventType) -> InputEvent? {
            EasyConnButton.inputEvent(from: EasyConnButton.Event(code: 4161, type: type, channel: nil))
        }
        XCTAssertEqual(mapped(.click), .key(KeyEvent(.next)))
        XCTAssertEqual(mapped(.longPress), .key(KeyEvent(.next)))
        XCTAssertNil(mapped(.down), "按下不触发")
        XCTAssertNil(mapped(.up))
        XCTAssertNil(mapped(.doubleClick))
        let onePress: [EasyConnButton.EventType] = [.down, .up, .click]
        XCTAssertEqual(onePress.compactMap(mapped).count, 1, "一次按键只触发一遍")
    }

    /// 切歌和播放/暂停切换三个键：同一个键 500 毫秒之内又来一次的不算；满 500 毫秒的算；各键各算各的；别的键不管。
    func testTrackKeysAreDebouncedForHalfASecond() {
        func event(_ code: Int) -> EasyConnButton.Event {
            EasyConnButton.Event(code: code, type: .click, channel: nil)
        }
        var debounce = EasyConnButton.Debounce()
        XCTAssertTrue(debounce.admits(event(4161), atNanos: 1_000_000_000))
        XCTAssertFalse(debounce.admits(event(4161), atNanos: 1_000_000_001))
        XCTAssertFalse(debounce.admits(event(4161), atNanos: 1_499_999_999), "差 1 纳秒不到 500 毫秒")
        XCTAssertTrue(debounce.admits(event(4161), atNanos: 1_500_000_000), "从上一次算数的那一下起满 500 毫秒")
        XCTAssertTrue(debounce.admits(event(4162), atNanos: 1_500_000_001), "上一首和下一首各算各的")
        XCTAssertFalse(debounce.admits(event(4162), atNanos: 1_600_000_000))
        XCTAssertTrue(debounce.admits(event(4167), atNanos: 1_600_000_001), "播放/暂停切换各算各的")
        XCTAssertFalse(debounce.admits(event(4167), atNanos: 2_100_000_000), "4167 差 1 纳秒不到 500 毫秒")
        XCTAssertTrue(debounce.admits(event(4167), atNanos: 2_100_000_001), "4167 满 500 毫秒算数")
        // 别的键连着来都算数（音量键要能连按）。
        for code in [4176, 4177, 4359, 4160, 4224] {
            XCTAssertTrue(debounce.admits(event(code), atNanos: 1_600_000_000))
            XCTAssertTrue(debounce.admits(event(code), atNanos: 1_600_000_001))
        }
        // 钟往回走了（不该有，防一手）：算数，并从这一刻重新算。
        XCTAssertTrue(debounce.admits(event(4161), atNanos: 100))
        XCTAssertFalse(debounce.admits(event(4161), atNanos: 200))
        XCTAssertEqual(EasyConnButton.Debounce.interval, 500_000_000)
        XCTAssertEqual(EasyConnButton.Debounce.codes, [4161, 4162, 4167])
    }

    func testFuzzNeverCrashes() {
        var rng = SeededGenerator()
        for _ in 0..<1000 {
            let n = Int.random(in: 0...48, using: &rng)
            _ = try? EasyConnButton.parse(
                Data((0..<n).map { _ in UInt8.random(in: 0...255, using: &rng) }))
        }
    }
}
