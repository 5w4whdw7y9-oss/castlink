import CastLinkCore
import Foundation
import TLV8
import XCTest

/// TLV8 解码器的乱字节 / 变异模糊测试与超长连续分片回归测试。
/// 默认跑 ~3,000 次（< 0.1 s）；可通过环境变量 `CASTLINK_FUZZ_SCALE` 放大倍速长跑。
final class TLV8FuzzTests: XCTestCase {
    private static var scale: Int {
        max(1, Int(ProcessInfo.processInfo.environment["CASTLINK_FUZZ_SCALE"] ?? "") ?? 1)
    }

    func testTLV8DecodeNeverCrashesOnRandomAndMutatedInputs() {
        var rng = FuzzRNG(seed: 0x71_76_0001)
        let validSamples: [Data] = [
            Data(),
            TLV8.encode([
                TLV8.Item(type: 0x06, value: Data([0x01])),
                TLV8.Item(type: 0x03, value: Data(repeating: 0xAB, count: 384)),
                TLV8.Item(type: 0x05, value: Data(repeating: 0xCD, count: 520)),
            ]),
            TLV8.encode([
                TLV8.Item(type: 0x01, value: Data(repeating: 0x11, count: 255)),
                TLV8.Item(type: TLV8.separator, value: Data()),
                TLV8.Item(type: 0x01, value: Data(repeating: 0x22, count: 10)),
            ]),
        ]

        let iterations = 3_000 * Self.scale
        for i in 0..<iterations {
            let input: Data
            if i % 3 == 0 {
                let len = Int(rng.next() % 512)
                input = rng.bytes(count: len)
            } else {
                let base = validSamples[i % validSamples.count]
                input = rng.mutate(base)
            }
            // 同时测试非零 startIndex 切片（Data.SubSequence 常见于网络读缓冲切分）。
            let padded = Data([0xFE, 0xED, 0xFA]) + input
            let sliced = padded.dropFirst(3)
            for candidate in [input, sliced] {
                do {
                    let decoded = try TLV8.decode(candidate)
                    _ = TLV8.encode(decoded)
                } catch is ProtocolError {
                    // 合法报错。
                } catch {
                    XCTFail("TLV8.decode 只应抛 ProtocolError，实际 \(error)")
                }
            }
        }
    }

    /// 回归测试：海量连续 255 字节同类型分片必须线性时间完成（修复原先 `last.value + value` O(n²) 复制）。
    func testManyConsecutiveFullFragmentsDecodeLinearlyWithoutExploding() throws {
        let fragmentCount = 2_000
        let totalPayload = fragmentCount * 255
        var wire = Data(capacity: fragmentCount * 257)
        let chunk = Data(repeating: 0x5A, count: 255)
        for _ in 0..<fragmentCount {
            wire.append(0x03)
            wire.append(255)
            wire.append(chunk)
        }
        let items = try TLV8.decode(wire)
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items[0].type, 0x03)
        XCTAssertEqual(items[0].value.count, totalPayload)
    }
}

private struct FuzzRNG {
    var state: UInt64
    init(seed: UInt64) { self.state = seed }

    mutating func next() -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return state
    }

    mutating func bytes(count: Int) -> Data {
        var out = Data(count: count)
        for i in 0..<count { out[i] = UInt8(truncatingIfNeeded: next() >> 24) }
        return out
    }

    mutating func mutate(_ base: Data) -> Data {
        var copy = [UInt8](base)
        switch next() % 5 {
        case 0:  // 翻位
            if !copy.isEmpty {
                let idx = Int(next() % UInt64(copy.count))
                copy[idx] ^= UInt8(1 << (next() % 8))
            }
        case 1:  // 截断
            if !copy.isEmpty {
                let cut = Int(next() % UInt64(copy.count))
                copy.removeSubrange(cut...)
            }
        case 2:  // 改长度字节为边界值 0 / 255
            if copy.count >= 2 {
                let idx = Int(next() % UInt64(copy.count - 1)) + 1
                copy[idx] = (next() % 2 == 0) ? 0xFF : 0x00
            }
        case 3:  // 拼接尾部乱字节
            copy.append(contentsOf: bytes(count: Int(next() % 32)))
        default:  // 拼接两份
            copy.append(contentsOf: base.prefix(Int(next() % UInt64(max(1, base.count)))))
        }
        return Data(copy)
    }
}
