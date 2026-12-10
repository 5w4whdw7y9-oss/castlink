import Foundation

/// 随机字节源。真实=系统 CSPRNG；仿真=可注入定种子（确定性测试）。
public protocol RandomSource: Sendable {
    func bytes(_ count: Int) -> Data
}
