import Foundation
import XCTest

@testable import WebSocketCodec

/// 帧编解码。带「RFC」字样的用例逐字节取自 RFC 6455 §5.7 的示例。
final class WebSocketFrameTests: XCTestCase {
    private let hello = Data("Hello".utf8)
    private let rfcMask: [UInt8] = [0x37, 0xFA, 0x21, 0x3D]

    private func decodeAll(_ bytes: Data, role: WebSocketFrameDecoder.Role) throws -> [WebSocketFrame] {
        var decoder = WebSocketFrameDecoder(role: role)
        decoder.append(bytes)
        var frames: [WebSocketFrame] = []
        while let frame = try decoder.next() { frames.append(frame) }
        return frames
    }

    // MARK: - RFC 6455 §5.7 向量

    func testRFCSingleFrameUnmaskedText() throws {
        let wire = Data([0x81, 0x05, 0x48, 0x65, 0x6C, 0x6C, 0x6F])
        XCTAssertEqual(WebSocketFrame(opcode: .text, payload: hello).encoded(), wire)
        XCTAssertEqual(try decodeAll(wire, role: .client), [WebSocketFrame(opcode: .text, payload: hello)])
    }

    func testRFCSingleFrameMaskedText() throws {
        let wire = Data([0x81, 0x85, 0x37, 0xFA, 0x21, 0x3D, 0x7F, 0x9F, 0x4D, 0x51, 0x58])
        XCTAssertEqual(WebSocketFrame(opcode: .text, payload: hello).encoded(maskKey: rfcMask), wire)
        XCTAssertEqual(try decodeAll(wire, role: .server), [WebSocketFrame(opcode: .text, payload: hello)])
    }

    func testRFCFragmentedUnmaskedText() throws {
        let wire = Data([0x01, 0x03, 0x48, 0x65, 0x6C, 0x80, 0x02, 0x6C, 0x6F])
        let frames = try decodeAll(wire, role: .client)
        XCTAssertEqual(
            frames,
            [
                WebSocketFrame(fin: false, opcode: .text, payload: Data("Hel".utf8)),
                WebSocketFrame(fin: true, opcode: .continuation, payload: Data("lo".utf8)),
            ])
        var assembler = WebSocketMessageAssembler()
        XCTAssertNil(try assembler.accept(frames[0]))
        XCTAssertEqual(try assembler.accept(frames[1]), .text(hello))
    }

    func testRFCUnmaskedPingAndMaskedPong() throws {
        let ping = Data([0x89, 0x05, 0x48, 0x65, 0x6C, 0x6C, 0x6F])
        XCTAssertEqual(WebSocketFrame(opcode: .ping, payload: hello).encoded(), ping)
        let pong = Data([0x8A, 0x85, 0x37, 0xFA, 0x21, 0x3D, 0x7F, 0x9F, 0x4D, 0x51, 0x58])
        XCTAssertEqual(WebSocketFrame(opcode: .pong, payload: hello).encoded(maskKey: rfcMask), pong)
        XCTAssertEqual(try decodeAll(pong, role: .server), [WebSocketFrame(opcode: .pong, payload: hello)])
    }

    func testRFC256ByteBinaryUsesSixteenBitLength() throws {
        let payload = Data((0..<256).map { UInt8($0 & 0xFF) })
        let wire = WebSocketFrame(opcode: .binary, payload: payload).encoded()
        XCTAssertEqual(wire.prefix(4), Data([0x82, 0x7E, 0x01, 0x00]))
        XCTAssertEqual(wire.count, 4 + 256)
        XCTAssertEqual(try decodeAll(wire, role: .client).first?.payload, payload)
    }

    func testRFC64KBinaryUsesSixtyFourBitLength() throws {
        let payload = Data(repeating: 0xAB, count: 65536)
        let wire = WebSocketFrame(opcode: .binary, payload: payload).encoded()
        XCTAssertEqual(wire.prefix(10), Data([0x82, 0x7F, 0, 0, 0, 0, 0, 0x01, 0, 0]))
        XCTAssertEqual(try decodeAll(wire, role: .client).first?.payload, payload)
    }

    // MARK: - 长度边界与增量喂入

    func testLengthEncodingBoundaries() throws {
        for (length, header) in [(125, 2), (126, 4), (65535, 4), (65536, 10)] {
            let payload = Data(repeating: 0x5A, count: length)
            let wire = WebSocketFrame(opcode: .binary, payload: payload).encoded()
            XCTAssertEqual(wire.count, header + length, "负载 \(length)")
            XCTAssertEqual(try decodeAll(wire, role: .client).first?.payload.count, length)
        }
    }

    func testMaskedRoundTripAtAllLengthClasses() throws {
        for length in [0, 1, 3, 4, 5, 125, 126, 70000] {
            let payload = Data((0..<length).map { UInt8(truncatingIfNeeded: $0 &* 7) })
            let wire = WebSocketFrame(opcode: .binary, payload: payload).encoded(maskKey: [1, 2, 3, 4])
            XCTAssertEqual(try decodeAll(wire, role: .server).first?.payload, payload, "负载 \(length)")
        }
    }

    func testByteByByteFeedingYieldsSameFrames() throws {
        let wire =
            WebSocketFrame(opcode: .text, payload: hello).encoded(maskKey: rfcMask)
            + WebSocketFrame(opcode: .binary, payload: Data(repeating: 9, count: 300)).encoded(maskKey: [
                9, 8, 7, 6,
            ])
            + WebSocketFrame(opcode: .ping).encoded(maskKey: [0, 0, 0, 0])
        var decoder = WebSocketFrameDecoder(role: .server)
        var frames: [WebSocketFrame] = []
        for byte in wire {
            decoder.append(Data([byte]))
            while let frame = try decoder.next() { frames.append(frame) }
        }
        XCTAssertEqual(frames, try decodeAll(wire, role: .server))
        XCTAssertEqual(frames.map(\.opcode), [.text, .binary, .ping])
    }

    func testIncompleteFrameReturnsNilWithoutConsuming() throws {
        let wire = WebSocketFrame(opcode: .binary, payload: Data(repeating: 1, count: 200)).encoded()
        var decoder = WebSocketFrameDecoder(role: .client)
        decoder.append(wire.prefix(150))
        XCTAssertNil(try decoder.next())
        decoder.append(wire.suffix(from: 150))
        XCTAssertEqual(try decoder.next()?.payload.count, 200)
        XCTAssertNil(try decoder.next())
    }

    // MARK: - 协议违例（RFC 6455 §5.1 / §5.2 / §5.5）

    private func assertViolation(_ bytes: [UInt8], role: WebSocketFrameDecoder.Role, _ message: String) {
        XCTAssertThrowsError(try decodeAll(Data(bytes), role: role), message) { error in
            XCTAssertEqual((error as? WebSocketError)?.closeCode, 1002, message)
        }
    }

    func testServerRejectsUnmaskedClientFrame() {
        assertViolation([0x81, 0x05, 0x48, 0x65, 0x6C, 0x6C, 0x6F], role: .server, "客户端帧必须掩码")
    }

    func testClientRejectsMaskedServerFrame() {
        assertViolation(
            [0x81, 0x85, 0x37, 0xFA, 0x21, 0x3D, 0x7F, 0x9F, 0x4D, 0x51, 0x58], role: .client, "服务端帧不得掩码")
    }

    func testRejectsReservedBitsAndUnknownOpcodes() {
        assertViolation([0xC1, 0x00], role: .client, "RSV1 置位但没协商扩展（如 permessage-deflate）")
        assertViolation([0x83, 0x00], role: .client, "操作码 3 未定义")
        assertViolation([0x8B, 0x00], role: .client, "操作码 0xB 未定义")
    }

    func testRejectsMalformedControlFrames() {
        assertViolation([0x09, 0x00], role: .client, "控制帧不可分片（FIN=0）")
        assertViolation([0x89, 0x7E, 0x00, 0x7E], role: .client, "控制帧负载不得超过 125")
    }

    func testRejectsSixtyFourBitLengthWithHighBit() {
        assertViolation([0x82, 0x7F, 0x80, 0, 0, 0, 0, 0, 0, 0], role: .client, "64 位长度最高位必须为 0")
    }

    func testOversizedFrameIsRejectedBeforeBuffering() {
        var decoder = WebSocketFrameDecoder(role: .client, maxPayload: 1024)
        decoder.append(Data([0x82, 0x7E, 0x04, 0x01]))  // 声明 1025 字节，负载还没到
        XCTAssertThrowsError(try decoder.next()) { error in
            XCTAssertEqual(error as? WebSocketError, .messageTooBig)
            XCTAssertEqual((error as? WebSocketError)?.closeCode, 1009)
        }
    }

    // MARK: - 消息组装

    func testControlFrameMayInterleaveFragmentedMessage() throws {
        var assembler = WebSocketMessageAssembler()
        XCTAssertNil(
            try assembler.accept(WebSocketFrame(fin: false, opcode: .binary, payload: Data([1, 2]))))
        XCTAssertEqual(
            try assembler.accept(WebSocketFrame(opcode: .ping, payload: Data([7]))), .ping(Data([7])))
        XCTAssertNil(
            try assembler.accept(WebSocketFrame(fin: false, opcode: .continuation, payload: Data([3]))))
        XCTAssertEqual(
            try assembler.accept(WebSocketFrame(fin: true, opcode: .continuation, payload: Data([4]))),
            .binary(Data([1, 2, 3, 4])))
    }

    func testFragmentationViolations() {
        var orphan = WebSocketMessageAssembler()
        XCTAssertThrowsError(
            try orphan.accept(WebSocketFrame(opcode: .continuation, payload: Data([1]))), "无头续帧")

        var nested = WebSocketMessageAssembler()
        XCTAssertNoThrow(
            try nested.accept(WebSocketFrame(fin: false, opcode: .text, payload: Data("a".utf8))))
        XCTAssertThrowsError(
            try nested.accept(WebSocketFrame(opcode: .text, payload: Data("b".utf8))), "消息嵌套")
    }

    func testAssembledMessageSizeLimit() {
        var assembler = WebSocketMessageAssembler(maxMessage: 10)
        XCTAssertNoThrow(
            try assembler.accept(WebSocketFrame(fin: false, opcode: .binary, payload: Data(count: 8))))
        XCTAssertThrowsError(
            try assembler.accept(WebSocketFrame(opcode: .continuation, payload: Data(count: 8)))
        ) {
            XCTAssertEqual($0 as? WebSocketError, .messageTooBig)
        }
    }

    func testTextMustBeValidUTF8() {
        var assembler = WebSocketMessageAssembler()
        XCTAssertThrowsError(
            try assembler.accept(WebSocketFrame(opcode: .text, payload: Data([0xC3, 0x28])))
        ) {
            XCTAssertEqual($0 as? WebSocketError, .invalidPayload)
            XCTAssertEqual(($0 as? WebSocketError)?.closeCode, 1007)
        }
        // 多字节字符被分片劈开是合法的：只在整条消息拼完后校验。
        var split = WebSocketMessageAssembler()
        let text = Data("投屏".utf8)
        XCTAssertNil(try? split.accept(WebSocketFrame(fin: false, opcode: .text, payload: text.prefix(2))))
        XCTAssertEqual(
            try? split.accept(WebSocketFrame(opcode: .continuation, payload: text.suffix(from: 2))),
            .text(text))
        // 二进制消息不做 UTF-8 校验。
        var binary = WebSocketMessageAssembler()
        XCTAssertEqual(
            try? binary.accept(WebSocketFrame(opcode: .binary, payload: Data([0xC3, 0x28]))),
            .binary(Data([0xC3, 0x28])))
    }

    func testCloseFrames() throws {
        var assembler = WebSocketMessageAssembler()
        XCTAssertEqual(try assembler.accept(WebSocketFrame(opcode: .close)), .close(code: nil, reason: ""))
        XCTAssertEqual(
            try assembler.accept(WebSocketFrame.close(code: 1001, reason: "bye")),
            .close(code: 1001, reason: "bye"))
        XCTAssertEqual(WebSocketFrame.close(code: 1000).encoded(), Data([0x88, 0x02, 0x03, 0xE8]))
        XCTAssertThrowsError(
            try assembler.accept(WebSocketFrame(opcode: .close, payload: Data([0x03]))), "1 字节负载")
        for code: UInt16 in [0, 999, 1004, 1005, 1006, 1015, 5000] {
            XCTAssertThrowsError(try assembler.accept(WebSocketFrame.close(code: code)), "关闭码 \(code) 不得上线")
        }
        for code: UInt16 in [1000, 1001, 1002, 1003, 1007, 1008, 1009, 1010, 1011, 3000, 4999] {
            XCTAssertNoThrow(try assembler.accept(WebSocketFrame.close(code: code)), "关闭码 \(code) 合法")
        }
    }

    func testCloseReasonIsTruncatedToControlFrameLimit() {
        let frame = WebSocketFrame.close(code: 1000, reason: String(repeating: "x", count: 500))
        XCTAssertEqual(frame.payload.count, 125)
    }

    // MARK: - 模糊

    func testRandomBytesNeverCrash() {
        var generator = SeededGenerator()
        for role in [WebSocketFrameDecoder.Role.server, .client] {
            for _ in 0..<500 {
                let length = Int.random(in: 0...64, using: &generator)
                var decoder = WebSocketFrameDecoder(role: role, maxPayload: 4096)
                decoder.append(Data((0..<length).map { _ in UInt8.random(in: 0...255, using: &generator) }))
                var assembler = WebSocketMessageAssembler(maxMessage: 4096)
                do {
                    while let frame = try decoder.next() { _ = try assembler.accept(frame) }
                } catch {
                    XCTAssertTrue(error is WebSocketError, "只允许抛协议错误")
                }
            }
        }
    }
}
