import Foundation

/// 定种子的随机源（SplitMix64）：相同种子产生确定序列。所有使用随机输入的用例均应通过本类型取数，
/// 以保证失败时可按种子原样重放。
/// 种子默认固定；想加大覆盖就用环境变量 `CASTLINK_FUZZ_SEED` 换种子多跑几遍。
struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var mixed = state
        mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
        mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
        return mixed ^ (mixed >> 31)
    }

    /// 这一遍用的种子。
    static var seedForThisRun: UInt64 {
        UInt64(ProcessInfo.processInfo.environment["CASTLINK_FUZZ_SEED"] ?? "") ?? 20_261_205
    }

    /// 写进失败信息里的十六进制。
    static func hex<Bytes: Sequence>(_ bytes: Bytes) -> String where Bytes.Element == UInt8 {
        bytes.map { String(format: "%02x", $0) }.joined()
    }
}
