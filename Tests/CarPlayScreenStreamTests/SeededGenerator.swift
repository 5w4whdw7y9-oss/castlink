import Foundation

/// 定种子的随机源（SplitMix64）：相同种子产生确定序列，确保随机输入用例失败后可按种子原样重放。
/// 使用随机输入的测试目标各放一份。
struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    /// 用例里直接用这个。种子默认固定；`CASTLINK_FUZZ_SEED=数字` 换一个（想加大覆盖就换种子多跑几遍）。
    init() { self.init(seed: Self.baseSeed) }

    static let baseSeed: UInt64 = {
        guard let text = ProcessInfo.processInfo.environment["CASTLINK_FUZZ_SEED"], let seed = UInt64(text)
        else { return 20_261_205 }
        print("随机输入的种子：\(seed)（来自 CASTLINK_FUZZ_SEED）")
        return seed
    }()

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var mixed = state
        mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
        mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
        return mixed ^ (mixed >> 31)
    }
}
