import CastLinkCore
import Foundation
import XCTest

@testable import IAP2

final class IAP2FrameTests: XCTestCase {

    func testRoundTrip() throws {
        for payload in [Data(), Data([0x01]), Data([0xAA, 0xBB, 0xCC, 0xDD])] {
            let packet = IAP2Frame.Packet(control: 0x80, payload: payload)
            let encoded = IAP2Frame.encode(packet)
            XCTAssertEqual(try IAP2Frame.decode(encoded), packet)
        }
    }

    func testWireLayout() {
        let encoded = IAP2Frame.encode(control: 0x40, payload: Data([0x10, 0x20]))
        // sync FF 5A, length=6+2+1=9, control 0x40, hdr cksum, payload, payload cksum
        XCTAssertEqual(encoded[encoded.startIndex], 0xFF)
        XCTAssertEqual(encoded[encoded.startIndex + 1], 0x5A)
        XCTAssertEqual(encoded[encoded.startIndex + 2], 0x00)
        XCTAssertEqual(encoded[encoded.startIndex + 3], 0x09)
        XCTAssertEqual(encoded[encoded.startIndex + 4], 0x40)
        XCTAssertEqual(encoded.count, 9)
    }

    func testHeaderChecksumZeroSum() {
        let encoded = IAP2Frame.encode(control: 0x11, payload: Data([0x01]))
        let headerSum = (0..<6).reduce(0) { $0 + Int(encoded[encoded.startIndex + $1]) }
        XCTAssertEqual(headerSum % 256, 0, "前 6 个头字节之和应 ≡ 0 mod 256")
    }

    func testPayloadChecksumZeroSum() {
        let payload = Data([0x7F, 0x80, 0x01])
        let encoded = IAP2Frame.encode(control: 0, payload: payload)
        let tail = Int(encoded[encoded.endIndex - 1])
        let sum = payload.reduce(0) { $0 + Int($1) } + tail
        XCTAssertEqual(sum % 256, 0)
    }

    func testRejectsBadSync() {
        var e = IAP2Frame.encode(control: 0, payload: Data([1]))
        e[e.startIndex] = 0x00
        XCTAssertThrowsError(try IAP2Frame.decode(e))
    }

    func testRejectsBadHeaderChecksum() {
        var e = IAP2Frame.encode(control: 0, payload: Data([1]))
        e[e.startIndex + 5] ^= 0xFF
        XCTAssertThrowsError(try IAP2Frame.decode(e))
    }

    func testRejectsBadPayloadChecksum() {
        var e = IAP2Frame.encode(control: 0, payload: Data([1, 2, 3]))
        e[e.endIndex - 1] ^= 0xFF
        XCTAssertThrowsError(try IAP2Frame.decode(e))
    }

    func testRejectsWrongLength() {
        var e = IAP2Frame.encode(control: 0, payload: Data([1, 2]))
        e[e.startIndex + 3] = 0xEE  // 篡改长度字段
        XCTAssertThrowsError(try IAP2Frame.decode(e))
    }

    func testRejectsTooShort() {
        XCTAssertThrowsError(try IAP2Frame.decode(Data([0xFF, 0x5A, 0, 7])))
    }

    func testFuzzNeverCrashes() {
        var rng = SeededGenerator()
        for _ in 0..<3000 {
            let n = Int.random(in: 0...40, using: &rng)
            let data = Data((0..<n).map { _ in UInt8.random(in: 0...255, using: &rng) })
            _ = try? IAP2Frame.decode(data)
        }
    }
}
