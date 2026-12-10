import CastLinkCore
import Foundation
import XCTest

@testable import CarLifeProtocol

/// CarLife 分帧 / proto2 子集 / 认证的内核测试。
final class CarLifeProtocolTests: XCTestCase {

    // MARK: - 分帧

    func testShortHeaderRoundTrip() throws {
        let message = CarLifeMessage(channel: 1, id: 65538, payload: Data([1, 2, 3]))
        let wire = try CarLifeFraming.encode(message)
        XCTAssertEqual(wire.count, 8 + 3)
        XCTAssertEqual(wire.prefix(4), Data([0, 3, 0, 0]), "短头：len BE16 + 2 字节 0")
        XCTAssertEqual(wire.subdata(in: 4..<8), Data([0, 1, 0, 2]), "id BE32")
        var buffer = wire
        XCTAssertEqual(try CarLifeFraming.take(from: &buffer, channel: 1), message)
        XCTAssertTrue(buffer.isEmpty)
    }

    func testLongHeaderRoundTrip() throws {
        let message = CarLifeMessage(channel: 2, id: 131073, payload: Data(repeating: 7, count: 70000))
        let wire = try CarLifeFraming.encode(message)
        XCTAssertEqual(wire.count, 12 + 70000)
        var buffer = wire
        XCTAssertEqual(try CarLifeFraming.take(from: &buffer, channel: 2), message)
    }

    func testFragmentationAndCoalescing() throws {
        let first = CarLifeMessage(channel: 6, id: 425998, payload: Data([9]))
        let second = CarLifeMessage(channel: 6, id: 425985, payload: Data([8, 8]))
        var buffer = try CarLifeFraming.encode(first) + CarLifeFraming.encode(second)
        let partial = buffer.prefix(5)
        var incomplete = Data(partial)
        XCTAssertNil(try CarLifeFraming.take(from: &incomplete, channel: 6), "半包返回 nil")
        XCTAssertEqual(try CarLifeFraming.take(from: &buffer, channel: 6), first)
        XCTAssertEqual(try CarLifeFraming.take(from: &buffer, channel: 6), second)
    }

    func testLimits() throws {
        XCTAssertThrowsError(
            try CarLifeFraming.encode(
                CarLifeMessage(channel: 1, id: 1, payload: Data(count: 70000))),
            "短头超 65535 拒绝")
        // 入站超限（长头声称 8MiB）。
        var header = Data([0x00, 0x80, 0x00, 0x00, 0, 0, 0, 0, 0, 0, 0, 1])
        XCTAssertThrowsError(try CarLifeFraming.take(from: &header, channel: 2))
    }

    func testFramingFuzzNeverCrashes() {
        var rng = SeededGenerator()
        for _ in 0..<2000 {
            let n = Int.random(in: 0...64, using: &rng)
            var buffer = Data((0..<n).map { _ in UInt8.random(in: 0...255, using: &rng) })
            for channel in [1, 2, 6] {
                var copy = buffer
                do {
                    while let _ = try CarLifeFraming.take(from: &copy, channel: channel) {}
                } catch is ProtocolError {
                    // 预期
                } catch {
                    return XCTFail("只应抛 ProtocolError，实际 \(error)")
                }
            }
            buffer.removeAll()
        }
    }

    // MARK: - proto2 子集

    func testProtoRoundTrip() throws {
        let nested = CarLifeProtoWriter().text(1, "CONTENT_ENCRYPTION").number(2, 1).data
        let wire = CarLifeProtoWriter()
            .number(1, 3)
            .number(2, -1)  // 负数走 64 位 varint
            .text(3, "你好")
            .bytes(2, nested)  // 与字段 2 的 varint 并存：varint 收 integers、bytes 收 strings
            .data
        let proto = try CarLifeProto(parsing: wire)
        XCTAssertEqual(proto.number(1), 3)
        XCTAssertEqual(proto.number(2), -1)
        XCTAssertEqual(proto.text(3), "你好")
        let inner = proto.messages(2)
        XCTAssertEqual(inner.count, 1)
        XCTAssertEqual(inner[0].text(1), "CONTENT_ENCRYPTION")
        XCTAssertEqual(inner[0].number(2), 1)
    }

    func testProtoSkipsUnknownWireTypes() throws {
        // fixed64(字段1) + fixed32(字段2) + varint(字段3=5)：前两者跳过。
        var wire = Data()
        wire.append(contentsOf: [0x09])  // field 1, wire 1
        wire.append(contentsOf: Array(repeating: 0xAA, count: 8))
        wire.append(contentsOf: [0x15])  // field 2, wire 5
        wire.append(contentsOf: [1, 2, 3, 4])
        wire.append(contentsOf: [0x18, 5])  // field 3 varint 5
        let proto = try CarLifeProto(parsing: wire)
        XCTAssertNil(proto.number(1))
        XCTAssertEqual(proto.number(3), 5)
    }

    func testProtoGroupSkipped() throws {
        // group：field 4 start(0x23) … end(0x24)，内部 varint 不收集。
        var wire = Data([0x23, 0x08, 0x07, 0x24])
        wire.append(contentsOf: [0x28, 9])  // field 5 varint 9
        let proto = try CarLifeProto(parsing: wire)
        XCTAssertNil(proto.number(1))
        XCTAssertEqual(proto.number(5), 9)
    }

    func testProtoRejectsMalformed() {
        XCTAssertThrowsError(try CarLifeProto(parsing: Data([0x0A, 0xFF])), "长度越界")
        XCTAssertThrowsError(try CarLifeProto(parsing: Data([0x00, 0x01])), "字段号 0 非法")
        XCTAssertThrowsError(try CarLifeProto(parsing: Data([0x80])), "varint 截断")
    }

    func testProtoFuzzNeverCrashes() {
        var rng = SeededGenerator()
        for _ in 0..<3000 {
            let n = Int.random(in: 0...64, using: &rng)
            let data = Data((0..<n).map { _ in UInt8.random(in: 0...255, using: &rng) })
            do {
                _ = try CarLifeProto(parsing: data)
            } catch is ProtocolError {
                // 预期
            } catch {
                return XCTFail("只应抛 ProtocolError，实际 \(error)")
            }
        }
    }

    // MARK: - 认证

    func testAuthAnswerVector() throws {
        // 独立向量：python hashlib.md5("CARLIFEDemoBrandRelay1abc123")。
        let answer = try CarLifeAuth.answer(
            brand: "DemoBrand", model: "Relay", sdk: "1", challenge: "2.0;abc123")
        XCTAssertEqual(answer, "a186cd85c545b8714d18032ff3e184d8")
    }

    func testAuthRejectsBadChallenge() {
        XCTAssertThrowsError(
            try CarLifeAuth.answer(brand: "a", model: "b", sdk: "1", challenge: "1.0;x"))
        XCTAssertThrowsError(
            try CarLifeAuth.answer(brand: "a", model: "b", sdk: "1", challenge: "2.0;"))
    }
}
