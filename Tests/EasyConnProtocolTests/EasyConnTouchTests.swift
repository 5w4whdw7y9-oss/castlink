import CastLinkCore
import Foundation
import XCTest

@testable import EasyConnProtocol

final class EasyConnTouchTests: XCTestCase {

    private func packet(type: UInt16, x: UInt16, y: UInt16, slot: UInt16, key: UInt16)
        -> EasyConnFraming.Packet
    {
        var body = Data()
        body += EasyConnFraming.le(UInt32(type), 2)
        body += EasyConnFraming.le(UInt32(x), 2)
        body += EasyConnFraming.le(UInt32(y), 2)
        body += EasyConnFraming.le(UInt32(slot), 2)
        body += EasyConnFraming.le(UInt32(key), 2)
        return EasyConnFraming.Packet(command: EasyConnTouch.command, body: body)
    }

    func testAllPhases() {
        XCTAssertEqual(
            EasyConnTouch.parse(packet(type: 0, x: 10, y: 20, slot: 0, key: 0))?.phase, .down)
        XCTAssertEqual(
            EasyConnTouch.parse(packet(type: 2, x: 10, y: 20, slot: 0, key: 0))?.phase, .move)
        XCTAssertEqual(
            EasyConnTouch.parse(packet(type: 1, x: 10, y: 20, slot: 0, key: 0))?.phase, .up)
        XCTAssertEqual(
            EasyConnTouch.parse(packet(type: 3, x: 10, y: 20, slot: 0, key: 0))?.phase, .up)
    }

    func testRejectsUnknownPhase() {
        XCTAssertNil(EasyConnTouch.parse(packet(type: 7, x: 1, y: 1, slot: 0, key: 0)))
    }

    func testRejectsKeyAndMultiFinger() {
        XCTAssertNil(EasyConnTouch.parse(packet(type: 0, x: 1, y: 1, slot: 0, key: 5)))  // 按键
        XCTAssertNil(EasyConnTouch.parse(packet(type: 0, x: 1, y: 1, slot: 1, key: 0)))  // 多指
    }

    func testRejectsWrongCommandOrLength() {
        XCTAssertNil(
            EasyConnTouch.parse(EasyConnFraming.Packet(command: 0x1234, body: Data(count: 10))))
        XCTAssertNil(
            EasyConnTouch.parse(
                EasyConnFraming.Packet(command: EasyConnTouch.command, body: Data(count: 8))))
    }

    // MARK: - 控制通道触控（0x20）

    private func controlPacket(type: UInt16, x: UInt16, y: UInt16, slot: UInt16)
        -> EasyConnFraming.Packet
    {
        var body = Data()
        body += EasyConnFraming.le(UInt32(type), 2)
        body += EasyConnFraming.le(UInt32(x), 2)
        body += EasyConnFraming.le(UInt32(y), 2)
        body += EasyConnFraming.le(UInt32(slot), 2)
        body += EasyConnFraming.le(0xBEEF, 2)  // keyCode：触控包此字段未定义，须被忽略
        body += EasyConnFraming.le(0x1234_5678) + EasyConnFraming.le(0)  // 时间戳
        return EasyConnFraming.Packet(command: EasyConnTouch.controlCommand, body: body)
    }

    func testControlAllPhases() {
        // 线上 eventType = 枚举值 + 1：1=UP、2=DOWN、3=MOVE。
        XCTAssertEqual(
            EasyConnTouch.parseControl(controlPacket(type: 1, x: 10, y: 20, slot: 0))?.phase, .up)
        XCTAssertEqual(
            EasyConnTouch.parseControl(controlPacket(type: 2, x: 10, y: 20, slot: 0))?.phase, .down)
        XCTAssertEqual(
            EasyConnTouch.parseControl(controlPacket(type: 3, x: 10, y: 20, slot: 0))?.phase, .move)
        let event = EasyConnTouch.parseControl(controlPacket(type: 2, x: 1008, y: 378, slot: 0))
        XCTAssertEqual(event?.x, 1008)
        XCTAssertEqual(event?.y, 378)
    }

    func testControlKeyEvent() {
        // eventType=4 → 系统按键，keyCode 在 body[8..10)。
        var body = Data()
        body += EasyConnFraming.le(4, 2)
        body += EasyConnFraming.le(0, 2) + EasyConnFraming.le(0, 2) + EasyConnFraming.le(0, 2)
        body += EasyConnFraming.le(0x414, 2)
        body += EasyConnFraming.le(0) + EasyConnFraming.le(0)
        let packet = EasyConnFraming.Packet(command: EasyConnTouch.controlCommand, body: body)
        XCTAssertEqual(EasyConnTouch.parseControlEvent(packet), .key(0x414))
        XCTAssertNil(EasyConnTouch.parseControl(packet), "按键不应被当成触控")
        XCTAssertEqual(EasyConnTouch.keyInputEvent(code: 0x414), .key(KeyEvent(.back)))
        XCTAssertNil(EasyConnTouch.keyInputEvent(code: 0x999), "未知键码返回 nil")
    }

    func testKeyCodeTableCoversAuthoritativeRange() {
        // HOME=0x412 起、RIGHT=0x429 止，共 18 个，码段 0x41a..0x41f 空缺。
        XCTAssertEqual(EasyConnTouch.keyCodes.count, 18)
        XCTAssertEqual(EasyConnTouch.keyCodes[0x412], .home)
        XCTAssertEqual(EasyConnTouch.keyCodes[0x419], .stop)
        XCTAssertEqual(EasyConnTouch.keyCodes[0x420], .next)
        XCTAssertEqual(EasyConnTouch.keyCodes[0x429], .right)
        XCTAssertNil(EasyConnTouch.keyCodes[0x41A])
    }

    /// 控制通道的包最短 10 字节：末尾 8 个字节的时间戳可有可无。10 字节的、带了不满
    /// 8 个字节尾巴的、带时间戳的 18 字节、再长的，读出来都一样。
    func testTheTimestampAtTheEndOfAControlPacketIsOptional() {
        let touch = controlPacket(type: 2, x: 300, y: 200, slot: 3).body
        let key = controlPacket(type: 4, x: 0, y: 0, slot: 0).body
        XCTAssertEqual(touch.count, 18)
        XCTAssertEqual(EasyConnTouch.minimumControlBody, 10)
        for length in [10, 11, 17, 18, 26] {
            let padded = touch + Data(count: 8)
            let packet = EasyConnFraming.Packet(
                command: EasyConnTouch.controlCommand, body: padded.prefix(length))
            XCTAssertEqual(
                EasyConnTouch.parseControlEvent(packet),
                .touch(EasyConnTouch.Event(phase: .down, x: 300, y: 200, slot: 3)), "\(length) 字节的触控")
            let keyPacket = EasyConnFraming.Packet(
                command: EasyConnTouch.controlCommand, body: (key + Data(count: 8)).prefix(length))
            XCTAssertEqual(EasyConnTouch.parseControlEvent(keyPacket), .key(0xBEEF), "\(length) 字节的按键")
        }
    }

    func testControlRejectsBadInput() {
        XCTAssertNil(
            EasyConnTouch.parseControl(controlPacket(type: 0, x: 1, y: 1, slot: 0)), "0 非法")
        XCTAssertNil(
            EasyConnTouch.parseControl(controlPacket(type: 4, x: 1, y: 1, slot: 0)), "4 非法")
        let full = controlPacket(type: 2, x: 5, y: 6, slot: 1).body
        XCTAssertNil(
            EasyConnTouch.parseControlEvent(
                EasyConnFraming.Packet(command: EasyConnTouch.controlCommand, body: full.prefix(9))),
            "不足 10 字节")
        XCTAssertNil(
            EasyConnTouch.parseControl(
                EasyConnFraming.Packet(command: 0x21, body: Data(count: 18))), "命令不符")
    }

    /// 多指：每根手指各发一包，slot 即手指编号，必须原样带到统一触控事件的 pointerID。
    func testControlMultiTouchCarriesSlot() {
        let second = EasyConnTouch.parseControl(controlPacket(type: 2, x: 300, y: 200, slot: 1))
        XCTAssertEqual(second, EasyConnTouch.Event(phase: .down, x: 300, y: 200, slot: 1))

        let moved = EasyConnTouch.parseControl(controlPacket(type: 3, x: 310, y: 190, slot: 1))
        XCTAssertEqual(moved?.phase, .move)
        XCTAssertEqual(moved?.slot, 1)

        guard let event = second,
            case .touch(let touch)? = EasyConnTouch.inputEvent(
                from: event, captureWidth: 600, captureHeight: 400)
        else { return XCTFail("第二根手指应映射成触控事件") }
        XCTAssertEqual(touch.pointerID, 1, "slot 应成为 pointerID")
        XCTAssertEqual(touch.phase, .began)
        XCTAssertEqual(touch.point.x, 0.5, accuracy: 1e-9)
        XCTAssertEqual(touch.point.y, 0.5, accuracy: 1e-9)

        // 单指仍是 pointerID 0。
        let first = EasyConnTouch.Event(phase: .down, x: 1, y: 1, slot: 0)
        if case .touch(let t)? = EasyConnTouch.inputEvent(
            from: first, captureWidth: 10, captureHeight: 10)
        {
            XCTAssertEqual(t.pointerID, 0)
        } else {
            XCTFail("应为 touch")
        }
    }

    func testInputEventAllPhases() {
        let down = EasyConnTouch.Event(phase: .down, x: 50, y: 25, slot: 0)
        let event = EasyConnTouch.inputEvent(from: down, captureWidth: 100, captureHeight: 100)
        guard case .touch(let touch) = event else { return XCTFail("应为 touch") }
        XCTAssertEqual(touch.phase, .began)
        XCTAssertEqual(touch.point.x, 0.5, accuracy: 1e-9)
        XCTAssertEqual(touch.point.y, 0.25, accuracy: 1e-9)

        let move = EasyConnTouch.Event(phase: .move, x: 0, y: 0, slot: 0)
        if case .touch(let t) = EasyConnTouch.inputEvent(from: move, captureWidth: 10, captureHeight: 10) {
            XCTAssertEqual(t.phase, .moved)
        } else {
            XCTFail("应为 touch")
        }
        let up = EasyConnTouch.Event(phase: .up, x: 0, y: 0, slot: 0)
        if case .touch(let t) = EasyConnTouch.inputEvent(from: up, captureWidth: 10, captureHeight: 10) {
            XCTAssertEqual(t.phase, .ended)
        } else {
            XCTFail("应为 touch")
        }
    }

    /// 线上坐标比视图内的真实位置少一个留边偏移：加回去再归一化。两个方向各自加各自的。
    func testInputEventAddsTheViewOffsetBack() {
        let event = EasyConnTouch.Event(phase: .down, x: 474, y: 166, slot: 0)
        guard
            case .touch(let touch)? = EasyConnTouch.inputEvent(
                from: event, captureWidth: 1904, captureHeight: 672, offsetX: 2, offsetY: 3)
        else { return XCTFail("应为 touch") }
        XCTAssertEqual(touch.point.x * 1904, 476, accuracy: 1e-9)
        XCTAssertEqual(touch.point.y * 672, 169, accuracy: 1e-9)
    }

    /// 负的线上坐标先加偏移、再判断出不出界：-2 加 2 是第 0 列，-1 加 2 是第 1 列（都在画面里）；
    /// 加完仍为负的才贴到 0。先贴边再加的话，-2 会变成第 2 列。
    func testNegativeWireCoordinatesAreOffsetBeforeBeingClamped() {
        func column(_ wireX: Int, offsetX: Int) -> Double? {
            let event = EasyConnTouch.Event(phase: .down, x: wireX, y: 0, slot: 0)
            guard
                case .touch(let touch)? = EasyConnTouch.inputEvent(
                    from: event, captureWidth: 1904, captureHeight: 672, offsetX: offsetX, offsetY: 0)
            else { return nil }
            return touch.point.x * 1904
        }
        XCTAssertEqual(column(-2, offsetX: 2) ?? -1, 0, accuracy: 1e-9)
        XCTAssertEqual(column(-1, offsetX: 2) ?? -1, 1, accuracy: 1e-9)
        XCTAssertEqual(column(0, offsetX: 2) ?? -1, 2, accuracy: 1e-9)
        XCTAssertEqual(column(-5, offsetX: 2) ?? -1, 0, accuracy: 1e-9, "加回偏移仍在画面外：贴到左缘")
        XCTAssertEqual(column(-2, offsetX: 0) ?? -1, 0, accuracy: 1e-9, "不加偏移时负值贴到左缘")
    }

    /// 解析保留有符号的线上原值（控制通道 18 字节格式）。
    func testControlParseKeepsSignedWireCoordinates() {
        var body = Data()
        body += EasyConnFraming.le(2, 2)
        body += Data([0xFE, 0xFF])  // x = -2
        body += Data([0xFD, 0xFF])  // y = -3
        body += EasyConnFraming.le(0, 2) + EasyConnFraming.le(0xFFFF, 2)
        body += EasyConnFraming.le(0) + EasyConnFraming.le(0)
        let event = EasyConnTouch.parseControl(
            EasyConnFraming.Packet(command: EasyConnTouch.controlCommand, body: body))
        XCTAssertEqual(event?.x, -2)
        XCTAssertEqual(event?.y, -3)
    }

    func testInputEventRejectsZeroCapture() {
        let event = EasyConnTouch.Event(phase: .down, x: 1, y: 1, slot: 0)
        XCTAssertNil(EasyConnTouch.inputEvent(from: event, captureWidth: 0, captureHeight: 10))
        XCTAssertNil(EasyConnTouch.inputEvent(from: event, captureWidth: 10, captureHeight: 0))
    }

    func testMapToSourceLetterbox() {
        // 源 100x100 映射到采集 200x100：缩放 1.0，水平居中 origin=50。
        let mapped = EasyConnTouch.mapToSource(
            x: 150, y: 50, captureWidth: 200, captureHeight: 100,
            sourceWidth: 100, sourceHeight: 100)
        XCTAssertEqual(mapped?.x, 99)  // (150-50)/1=100 夹取到 sourceWidth-1
        XCTAssertEqual(mapped?.y, 50)
    }

    func testMapToSourceIdentity() {
        let mapped = EasyConnTouch.mapToSource(
            x: 30, y: 40, captureWidth: 100, captureHeight: 100,
            sourceWidth: 100, sourceHeight: 100)
        XCTAssertEqual(mapped?.x, 30)
        XCTAssertEqual(mapped?.y, 40)
    }

    func testMapToSourceRejectsDegenerate() {
        XCTAssertNil(
            EasyConnTouch.mapToSource(
                x: 1, y: 1, captureWidth: 0, captureHeight: 10, sourceWidth: 10, sourceHeight: 10))
        XCTAssertNil(
            EasyConnTouch.mapToSource(
                x: 1, y: 1, captureWidth: 10, captureHeight: 10, sourceWidth: 0, sourceHeight: 10))
    }
}
