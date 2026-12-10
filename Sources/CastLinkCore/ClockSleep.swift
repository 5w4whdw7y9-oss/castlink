import CastLinkPorts
import Foundation

extension TimeSource {
    /// 按这个时间源睡一段时间：到点醒；所在任务被取消时立刻醒，并撤掉定时器。
    ///
    /// 醒来不说明原因，调用方要区分时自己看 `Task.isCancelled`。虚拟时钟下要等测试 `advance`
    /// 才会到点，所以等待的长短由测试决定，与机器快慢无关。时长不为正、或任务进来时已经被取消，
    /// 立刻返回，不排定时器。
    public func sleep(for duration: TimeSpan) async {
        guard duration.nanos > 0, !Task.isCancelled else { return }
        let nap = Nap()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                nap.begin(continuation) { schedule(after: duration) { nap.wake() } }
            }
        } onCancel: {
            nap.wake()
        }
    }
}

/// 一次可以提前叫醒的睡眠：定时器到期和任务取消谁先到谁叫醒，只叫醒一次。
///
/// 两者都可能抢在 `begin` 之前到（定时器在排定的同时就到期，或任务进来时已经被取消），所以「已经叫过」
/// 要记下来，`begin` 发现后当场恢复。排定时器不在锁里做，免得同步回调的时钟反过来拿同一把锁互相等死。
private final class Nap: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    private var timer: (any CancelToken)?
    private var woken = false

    func begin(
        _ continuation: CheckedContinuation<Void, Never>,
        schedule: () -> any CancelToken
    ) {
        if lock.withLock({ woken }) {
            continuation.resume()
            return
        }
        let timer = schedule()
        let alreadyWoken = lock.withLock {
            if woken { return true }
            self.continuation = continuation
            self.timer = timer
            return false
        }
        if alreadyWoken {
            timer.cancel()
            continuation.resume()
        }
    }

    func wake() {
        let (pending, timer): (CheckedContinuation<Void, Never>?, (any CancelToken)?) = lock.withLock {
            woken = true
            defer {
                continuation = nil
                self.timer = nil
            }
            return (continuation, self.timer)
        }
        timer?.cancel()
        pending?.resume()
    }
}
