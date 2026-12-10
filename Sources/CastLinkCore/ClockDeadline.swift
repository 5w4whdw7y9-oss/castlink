import CastLinkPorts
import Foundation

extension TimeSource {
    /// 限时做一件事，时限按这个时间源计（虚拟时钟下要等测试 `advance` 才会到点）：
    /// - 时限内有了结果：给出它的返回值或它抛的错，定时器随即撤掉；
    /// - 到点还没有结果：取消这件事，等它收场，抛 `ProtocolError.timedOut(what)`；
    /// - 所在任务被取消：**不算到点**。这件事随之被取消，它怎么收场就怎么报——可能是返回值，也可能是
    ///   各种错。需要「被取消一律报取消」的调用方自己看 `Task.isCancelled`。
    ///
    /// 被包裹的操作必须响应取消：到点之后要等它结束才返回。它恰好在到点那一刻做出来的结果会被丢掉，
    /// 所以结果若是用完要收尾的东西（比如一条连接），不要用这个。时限不为正时当即到点。
    public func withDeadline<T: Sendable>(
        _ limit: TimeSpan, _ what: String, _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: DeadlineRace<T>.self) { group in
            group.addTask { .finished(try await operation()) }
            group.addTask {
                await self.sleep(for: limit)
                // 任务被取消时睡眠也会提前醒：那不是到点。这一头不下结论，由操作自己收场。
                if Task.isCancelled { return .timerWithdrawn }
                throw ProtocolError.timedOut(what)
            }
            while let outcome = try await group.next() {
                if case .finished(let value) = outcome {
                    group.cancelAll()
                    return value
                }
            }
            // 走不到这里：操作那一头总会给出返回值或抛错。
            throw CancellationError()
        }
    }
}

private enum DeadlineRace<T: Sendable>: Sendable {
    case finished(T)
    case timerWithdrawn
}
