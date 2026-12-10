import CastLinkCore
import Foundation
import XCTest

@testable import TLV8

final class TLV8Tests: XCTestCase {

    func testSingleItemRoundTrip() throws {
        let encoded = TLV8.encode(PairingTLV.Kind.state, Data([0x01]))
        XCTAssertEqual(Array(encoded), [0x06, 0x01, 0x01])
        XCTAssertEqual(try TLV8.decode(encoded), [TLV8.Item(type: 0x06, value: Data([0x01]))])
    }

    func testMultipleTypesRoundTrip() throws {
        let items = [
            TLV8.Item(type: 0x06, value: Data([0x03])),
            TLV8.Item(type: 0x01, value: Data("abc".utf8)),
            TLV8.Item(type: 0x03, value: Data([0xDE, 0xAD, 0xBE, 0xEF])),
        ]
        XCTAssertEqual(try TLV8.decode(TLV8.encode(items)), items)
    }

    func testEmptyValueItem() throws {
        let items = [TLV8.Item(type: 0xFF, value: Data())]
        let encoded = TLV8.encode(items)
        XCTAssertEqual(Array(encoded), [0xFF, 0x00])
        XCTAssertEqual(try TLV8.decode(encoded), items)
    }

    func testFragmentationOver255() throws {
        let big = Data((0..<300).map { UInt8($0 & 0xFF) })
        let encoded = TLV8.encode([TLV8.Item(type: 0x05, value: big)])
        // 应拆成 255 + 45 两片，同 type。
        XCTAssertEqual(encoded.count, 2 + 255 + 2 + 45)
        XCTAssertEqual(encoded[encoded.startIndex], 0x05)
        XCTAssertEqual(encoded[encoded.startIndex + 1], 255)
        // 解码拼回原值。
        let decoded = try TLV8.decode(encoded)
        XCTAssertEqual(decoded, [TLV8.Item(type: 0x05, value: big)])
    }

    func testExactly255NotOverMerged() throws {
        // 恰好 255 的单项，后面跟一个不同逻辑项但同 type，应保持为两项（用分隔符隔开）。
        let a = Data(repeating: 0x11, count: 255)
        let b = Data([0x22])
        var stream = TLV8.encode([TLV8.Item(type: 0x05, value: a)])
        stream += TLV8.encode([TLV8.Item(type: TLV8.separator, value: Data())])
        stream += TLV8.encode([TLV8.Item(type: 0x05, value: b)])
        let decoded = try TLV8.decode(stream)
        // 分隔符打断了续片：a、separator、b 三项。
        XCTAssertEqual(decoded.count, 3)
        XCTAssertEqual(decoded[0], TLV8.Item(type: 0x05, value: a))
        XCTAssertEqual(decoded[1].type, TLV8.separator)
        XCTAssertEqual(decoded[2], TLV8.Item(type: 0x05, value: b))
    }

    func testTwoFullFragmentsMerge() throws {
        // 510 字节 = 255 + 255，两满片应拼成一个值。
        let big = Data(repeating: 0x7A, count: 510)
        let encoded = TLV8.encode([TLV8.Item(type: 0x09, value: big)])
        XCTAssertEqual(try TLV8.decode(encoded), [TLV8.Item(type: 0x09, value: big)])
    }

    func testFirstValueLookup() {
        let items = [
            TLV8.Item(type: 0x06, value: Data([0x02])),
            TLV8.Item(type: 0x03, value: Data([0xAA])),
        ]
        XCTAssertEqual(TLV8.firstValue(0x03, in: items), Data([0xAA]))
        XCTAssertNil(TLV8.firstValue(0x99, in: items))
    }

    func testDecodeRejectsTruncated() {
        XCTAssertThrowsError(try TLV8.decode(Data([0x06])))  // 缺长度字节
        XCTAssertThrowsError(try TLV8.decode(Data([0x06, 0x04, 0x01, 0x02])))  // 值不足
    }

    func testDecodeEmpty() throws {
        XCTAssertEqual(try TLV8.decode(Data()), [])
    }

    func testFuzzNeverCrashes() {
        var rng = SeededGenerator()
        for _ in 0..<3000 {
            let n = Int.random(in: 0...80, using: &rng)
            let data = Data((0..<n).map { _ in UInt8.random(in: 0...255, using: &rng) })
            if let items = try? TLV8.decode(data) {
                // 能解码的，重新编码再解码应等价（分片归一后稳定）。
                let reencoded = TLV8.encode(items)
                XCTAssertEqual(try? TLV8.decode(reencoded), items)
            }
        }
    }

    func testPairingConstants() {
        XCTAssertEqual(PairingTLV.Kind.state, 0x06)
        XCTAssertEqual(PairingTLV.Kind.publicKey, 0x03)
        XCTAssertEqual(PairingTLV.Kind.separator, TLV8.separator)
        XCTAssertEqual(PairingTLV.State.m1, 1)
        XCTAssertEqual(PairingTLV.State.m6, 6)
        XCTAssertEqual(PairingTLV.PairError.authentication, 0x02)
        XCTAssertEqual(PairingTLV.HKDF.setupEncryptSalt, "Pair-Setup-Encrypt-Salt")
        XCTAssertEqual(PairingTLV.HKDF.verifyEncryptInfo, "Pair-Verify-Encrypt-Info")
    }
}
