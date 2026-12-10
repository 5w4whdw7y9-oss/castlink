import Foundation
import XCTest

/// 有时限地从一条流里按需取下一个。
///
/// 直接写 `await iterator.next()` 没有时限：被测的代码漏发了那一个值，用例不是败，而是整个测试进程挂在那里，
/// 直到整个测试运行被总时限中止。用这个取，到时限还没有就败在这一行。
///
/// 不提前把流抽干：取一个才向流要一个。「下游不取、上游就不被要」这类用例照样成立。
/// 同一时刻只许一个任务在取（和原来的迭代器一样）。
final class BoundedStreamIterator<Element: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var iterator: AsyncStream<Element>.Iterator

    init(_ stream: AsyncStream<Element>) {
        iterator = stream.makeAsyncIterator()
    }

    /// 下一个；流结束了是 nil。到时限还没有：记一条失败并抛错。
    func next(
        _ what: String = "流里的下一个", timeoutSeconds: Double = 10, file: StaticString = #filePath,
        line: UInt = #line
    ) async throws -> Element? {
        try await withTimeout(what, seconds: timeoutSeconds, file: file, line: line) { await self.pull() }
    }

    private func pull() async -> Element? {
        // 迭代器是个值，里面指着流的状态：拿出来用、用完放回去。
        var local = lock.withLock { iterator }
        let element = await local.next()
        lock.withLock { iterator = local }
        return element
    }
}
