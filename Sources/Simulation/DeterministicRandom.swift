import CastLinkPorts
import Foundation

/// 定种子随机源：相同种子产出相同字节，让依赖随机数的协议握手在测试里可复现。
public final class DeterministicRandom: RandomSource, @unchecked Sendable {
    private let lock = NSLock()
    private var state: UInt64

    public init(seed: UInt64 = 0x9E37_79B9_7F4A_7C15) {
        self.state = seed == 0 ? 1 : seed
    }

    public func bytes(_ count: Int) -> Data {
        lock.lock()
        defer { lock.unlock() }
        var out = Data(capacity: count)
        for _ in 0..<count {
            // xorshift64*
            state ^= state >> 12
            state ^= state << 25
            state ^= state >> 27
            let v = state &* 0x2545_F491_4F6C_DD1D
            out.append(UInt8(truncatingIfNeeded: v >> 56))
        }
        return out
    }
}
