import Foundation

/// 契约条款被违反。契约函数不依赖任何测试框架，违约就抛这个错；
/// 测试类里 `try await` 调用即可，没有 XCTest 的环境同样能跑。
public struct ContractViolation: Error, CustomStringConvertible, Sendable {
    public let description: String
    public init(_ description: String) { self.description = description }
}

func require(_ condition: @autoclosure () -> Bool, _ message: @autoclosure () -> String) throws {
    if !condition() { throw ContractViolation(message()) }
}

/// 条款在当前环境里验不了（本机没有局域网地址、没有 IPv6 等）。不是违约；测试类把它报成「跳过」。
public struct ContractNotApplicable: Error, CustomStringConvertible, Sendable {
    public let description: String
    public init(_ description: String) { self.description = description }
}

/// `within` 的限时到了。
struct ContractTimeout: Error, CustomStringConvertible, Sendable {
    let what: String
    let seconds: Double
    var description: String { "\(seconds) 秒内没有完成：\(what)" }
}

/// 限时执行。到时抛 `ContractTimeout` 并取消操作，但**不等它结束**——用任务组的话，退出前要等所有子任务，
/// 被限时的操作不响应取消时（等一个没人恢复的 continuation），调用方就跟着挂死。
///
/// 计时是队列上一件到点才做的活，不是一个睡着的任务：睡着的任务被撤掉时要抛一个「取消」，它紧跟在被限时的
/// 操作自己抛的错后面，苹果平台上报出来的失败就成了 `CancellationError()`、位置指着那一句睡眠，操作自己的
/// 那一句看不到。撤一件还没做的活不抛任何东西。
///
/// 那件活只弱抓着装结果的那个对象：排了点的活被撤掉之后，它抓着的东西要到那个点才放；强抓的话，每一次
/// 限时的结果（连上的连接、读到的数据）都会被多拿着「时限」那么久。到点那一下不会落空——等结果的这一段里
/// 这个对象一直有人拿着（等着它的这一帧，和还没做完的那个任务）。
func within<T: Sendable>(
    _ seconds: Double, _ what: String, _ work: @escaping @Sendable () async throws -> T
) async throws -> T {
    let race = Race<T>()
    let worker = Task {
        do {
            race.finish(.success(try await work()))
        } catch {
            race.finish(.failure(error))
        }
    }
    let expiry = DispatchWorkItem { [weak race] in
        race?.finish(.failure(ContractTimeout(what: what, seconds: seconds)))
    }
    DispatchQueue.global().asyncAfter(deadline: .now() + max(0, seconds), execute: expiry)
    let outcome = await race.wait()
    expiry.cancel()
    if case .failure(let error) = outcome, error is ContractTimeout { worker.cancel() }
    return try outcome.get()
}

/// 两个任务抢着交结果，先到的算数。
private final class Race<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var outcome: Result<T, any Error>?
    private var waiter: CheckedContinuation<Result<T, any Error>, Never>?

    func finish(_ result: Result<T, any Error>) {
        let pending: CheckedContinuation<Result<T, any Error>, Never>? = lock.withLock {
            guard outcome == nil else { return nil }
            outcome = result
            let current = waiter
            waiter = nil
            return current
        }
        pending?.resume(returning: result)
    }

    func wait() async -> Result<T, any Error> {
        await withCheckedContinuation { continuation in
            let ready: Result<T, any Error>? = lock.withLock {
                if let outcome { return outcome }
                waiter = continuation
                return nil
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }
}

/// 加锁的一个值：条款里跨任务记进度用。
final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) { stored = value }

    var value: Value { lock.withLock { stored } }
    func set(_ value: Value) { lock.withLock { stored = value } }
    func update(_ body: (inout Value) -> Void) { lock.withLock { body(&stored) } }
}

/// 在后台消费一条事件流并记下每个事件，供契约函数轮询断言。
final class EventLog<Event: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [Event] = []
    private var failure: (any Error)?
    private var finished = false
    private var task: Task<Void, Never>?

    init(_ stream: AsyncThrowingStream<Event, any Error>) {
        task = Task { [weak self] in
            do {
                for try await event in stream {
                    guard let self else { return }
                    self.lock.withLock { self.recorded.append(event) }
                }
                self?.lock.withLock { self?.finished = true }
            } catch {
                self?.lock.withLock {
                    self?.failure = error
                    self?.finished = true
                }
            }
        }
    }

    var events: [Event] { lock.withLock { recorded } }
    /// 流是否已结束（正常结束或出错）。
    var isFinished: Bool { lock.withLock { finished } }
    /// 流结束时带出的错误。
    var error: (any Error)? { lock.withLock { failure } }

    /// 停止消费（等同于消费方取消）。
    func cancel() { task?.cancel() }

    /// 轮询直到 `condition` 成立，返回当时的全部事件；超时即违约。
    @discardableResult
    func wait(
        _ what: String, patience: Double, until condition: @Sendable ([Event]) -> Bool
    ) async throws -> [Event] {
        let deadline = Date().addingTimeInterval(patience)
        while true {
            let snapshot = events
            if condition(snapshot) { return snapshot }
            if Date() >= deadline {
                throw ContractViolation("等了 \(patience) 秒仍未满足：\(what)。已收到 \(snapshot)")
            }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
    }

    /// 轮询直到流结束；超时即违约。
    func waitUntilFinished(_ what: String, patience: Double) async throws {
        let deadline = Date().addingTimeInterval(patience)
        while !isFinished {
            if Date() >= deadline { throw ContractViolation("等了 \(patience) 秒流仍未结束：\(what)") }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
    }
}
