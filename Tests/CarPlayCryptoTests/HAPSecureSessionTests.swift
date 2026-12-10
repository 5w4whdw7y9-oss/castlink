import CastLinkCore
import Foundation
import XCTest

@testable import CarPlayCrypto

/// HAP secure session（配对后加密通道）的自洽测试：A→B 的帧能被 B 解出，计数器/粘包/篡改正确处理。
final class HAPSecureSessionTests: XCTestCase {

    private func pair() -> (a: HAPSecureSession, b: HAPSecureSession) {
        let k1 = Data((0..<32).map { UInt8($0) })
        let k2 = Data((0..<32).map { UInt8(0xFF - $0) })
        // a 的发送键 = b 的接收键，反之亦然。
        return (HAPSecureSession(sendKey: k1, recvKey: k2), HAPSecureSession(sendKey: k2, recvKey: k1))
    }

    func testRoundTripMultipleFrames() throws {
        let (a, b) = pair()
        let messages = [Data("hello".utf8), Data([0x01, 0x02, 0x03]), Data()]
        var wire = Data()
        for m in messages { wire += try a.encrypt(m) }
        let decoded = try b.pushInbound(wire)
        XCTAssertEqual(decoded, messages, "多帧按序解出，计数器递增正确")
    }

    func testBothDirections() throws {
        let (a, b) = pair()
        let f1 = try a.encrypt(Data("a->b".utf8))
        XCTAssertEqual(try b.pushInbound(f1), [Data("a->b".utf8)])
        let f2 = try b.encrypt(Data("b->a".utf8))
        XCTAssertEqual(try a.pushInbound(f2), [Data("b->a".utf8)])
    }

    func testPartialThenComplete() throws {
        let (a, b) = pair()
        let frame = try a.encrypt(Data(repeating: 0xAB, count: 100))
        // 分两段喂入：先半包（无完整帧），再补齐。
        XCTAssertEqual(try b.pushInbound(frame.prefix(40)), [])
        XCTAssertEqual(
            try b.pushInbound(frame.suffix(from: frame.index(frame.startIndex, offsetBy: 40))),
            [Data(repeating: 0xAB, count: 100)])
    }

    func testTamperRejected() throws {
        let (a, b) = pair()
        var frame = try a.encrypt(Data("secret".utf8))
        frame[frame.count - 1] ^= 0xFF  // 篡改 tag
        XCTAssertThrowsError(try b.pushInbound(frame))
    }

    func testWrongCounterRejected() throws {
        let (a, b) = pair()
        _ = try a.encrypt(Data("frame0".utf8))  // a 的计数器前进，但这帧没发给 b
        let frame1 = try a.encrypt(Data("frame1".utf8))  // 用计数器 1 加密
        // b 的接收计数器是 0 → nonce 不匹配 → 解密失败。
        XCTAssertThrowsError(try b.pushInbound(frame1))
    }

    /// 收的一侧出过一次错，这条通道就作废了：后面再来好的帧也不收，缓冲也清掉
    /// （参考实现同样是出错就清缓冲、标成已关闭）。
    func testAFrameThatFailsToOpenClosesTheReceivingSide() throws {
        let (a, b) = pair()
        var bad = try a.encrypt(Data("one".utf8))
        bad[bad.count - 1] ^= 0xFF
        XCTAssertThrowsError(try b.pushInbound(bad))

        let good = try a.encrypt(Data("two".utf8))
        XCTAssertThrowsError(try b.pushInbound(good)) { error in
            guard case ProtocolError.closed = error else { return XCTFail("应报已关闭，实际：\(error)") }
        }
    }

    /// 一次送进来很多帧、最后带半帧：整帧全读出来，半帧等下一次。
    func testManyFramesInOneReadAreAllOpenedAndAHalfFrameWaits() throws {
        let (a, b) = pair()
        var glued = Data()
        var expected: [Data] = []
        for index in 0..<50 {
            let message = Data(repeating: UInt8(index), count: index * 7)
            expected.append(message)
            glued.append(try a.encrypt(message))
        }
        let tail = try a.encrypt(Data("tail".utf8))
        glued.append(tail.prefix(5))

        XCTAssertEqual(try b.pushInbound(glued), expected)
        XCTAssertEqual(try b.pushInbound(Data(tail.dropFirst(5))), [Data("tail".utf8)])
    }

    /// 计数到头了就不再用：再数下去会绕回 0，同一把密钥下同一个随机数就用了第二次。
    func testCountersAtTheirLimitAreNotUsedAgain() throws {
        let key = Data(repeating: 7, count: 32)
        let sender = HAPSecureSession(sendKey: key, recvKey: key, sendCounter: .max - 1, recvCounter: 0)
        let last = try sender.encrypt(Data("last".utf8))
        XCTAssertThrowsError(try sender.encrypt(Data("one more".utf8))) { error in
            guard case ProtocolError.limitExceeded = error else { return XCTFail("\(error)") }
        }

        let receiver = HAPSecureSession(sendKey: key, recvKey: key, sendCounter: 0, recvCounter: .max - 1)
        XCTAssertEqual(try receiver.pushInbound(last), [Data("last".utf8)])
        XCTAssertThrowsError(try receiver.pushInbound(last)) { error in
            guard case ProtocolError.limitExceeded = error else { return XCTFail("\(error)") }
        }
    }

    func testOversizeRejected() {
        let session = HAPSecureSession(sendKey: Data(count: 32), recvKey: Data(count: 32))
        XCTAssertThrowsError(try session.encrypt(Data(count: 70000)))
    }
}
