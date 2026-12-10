/// 用户操作的队列：界面上点的每一下排在这里，由一个任务按起的先后做完一件再做下一件。
///
/// 每一下各起一个任务的话，Swift 不保证先起的先到：「点开始、一两秒内点停止」可能停止先到（没东西可停）、开始后到，
/// 用户按了停止而投屏还在；连着拨两次设置，控制器落下的可能是旧的那次。和编排器里 `InputInjector` 同一个写法。
public final class OrderedActions: Sendable {
    private let queue: AsyncStream<@Sendable () async -> Void>.Continuation

    public init() {
        let (actions, queue) = AsyncStream<@Sendable () async -> Void>.makeStream()
        self.queue = queue
        Task {
            for await action in actions { await action() }
        }
    }

    /// 排进队列就返回。
    public func send(_ action: @escaping @Sendable () async -> Void) {
        queue.yield(action)
    }

    /// 排进队列，等它做完拿结果：排在它前面的都做完了它才开始。
    public func run<Result: Sendable>(_ action: @escaping @Sendable () async -> Result) async -> Result {
        await withCheckedContinuation { continuation in
            let outcome = queue.yield { continuation.resume(returning: await action()) }
            // 队列已经收了：不排了，直接做，免得等一个永远不会来的结果。
            if case .terminated = outcome {
                Task { continuation.resume(returning: await action()) }
            }
        }
    }

    /// 不再接新的。已经排着的照常做完。
    public func finish() {
        queue.finish()
    }
}
