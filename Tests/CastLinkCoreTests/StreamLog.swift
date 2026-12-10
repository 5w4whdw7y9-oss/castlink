import Foundation
import XCTest

/// 在后台消费一条会抛错的事件流并记下每个事件，供用例按「已收到几个」来等。
final class StreamLog<Element: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [Element] = []
    private var failure: (any Error)?
    private var finished = false
    private var task: Task<Void, Never>?

    init(_ stream: AsyncThrowingStream<Element, any Error>) {
        task = Task { [weak self] in
            do {
                for try await element in stream {
                    guard let self else { return }
                    self.lock.withLock { self.recorded.append(element) }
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

    /// 不会抛错的流同样能记。
    convenience init(_ stream: AsyncStream<Element>) {
        self.init(
            AsyncThrowingStream { continuation in
                let forwarding = Task {
                    for await element in stream { continuation.yield(element) }
                    continuation.finish()
                }
                continuation.onTermination = { _ in forwarding.cancel() }
            })
    }

    deinit { task?.cancel() }

    var elements: [Element] { lock.withLock { recorded } }
    var isFinished: Bool { lock.withLock { finished } }
    var error: (any Error)? { lock.withLock { failure } }

    func cancel() { task?.cancel() }

    /// 等到至少收到 `count` 个事件，返回前 `count` 个。超时是失败。
    func wait(
        count: Int, _ what: String, file: StaticString = #filePath, line: UInt = #line
    ) async throws -> [Element] {
        try await waitUntil(what, file: file, line: line) { self.elements.count >= count }
        return Array(elements.prefix(count))
    }
}
