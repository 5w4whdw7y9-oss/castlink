import Foundation

/// 靠次数的用例跑多少轮。
///
/// 平时跑缩短的轮数，整套测试才快得起来；原来的轮数用环境变量
/// `CASTLINK_FULL_ROUNDS=1` 打开。可定期开着它跑一遍；改了并发、收尾、资源释放这类
/// 代码时，推之前也应开着跑一遍相关的类：
///
///     CASTLINK_FULL_ROUNDS=1 .build/out/Products/Debug-linux-x86_64/FaultInjectionTests-test-runner \
///         FaultInjectionTests.StopWhileFramesFlowTests
///
/// 缩短的轮数怎么定的：这些用例各自的说明里写了它当初抓的是什么、撞上的机会有多大。
enum StressRounds {
    static let isFull = ProcessInfo.processInfo.environment["CASTLINK_FULL_ROUNDS"] == "1"

    /// 平时 `quick` 轮，开了全轮数时 `full` 轮。
    static func count(full: Int, quick: Int) -> Int { isFull ? full : quick }
}
