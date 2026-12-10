#if canImport(notify)
import CastLinkPorts
import Foundation
import notify

/// 跨进程信号端口的真实适配器：Darwin 通知（libnotify 的 `notify_post` / `notify_register_dispatch`）。
///
/// 通知的名字是全系统共用的，所以给一个前缀把自己的名字和别人的隔开；要互相听得到的几个进程用同一个前缀。
/// 当初用它的是主 App 和广播扩展。广播扩展已经随屏幕镜像那条路移除；这个适配器留着，现在 App 里没有用它的
/// 地方，只有用例在用。
///
/// macOS 上两个真进程实测过的行为：
/// 送达延迟不到 1 ms；注册之前发的不补送；自己发的自己也收得到。
/// 没实测的：iOS 上 App 与扩展之间是否一样；进程被挂起期间发的通知，醒来后给不给。后一条端口的约定是
/// 「醒来后自己先读一次」，不依赖它。
public final class DarwinNotificationSignal: CrossProcessSignal, Sendable {
    private let prefix: String
    private let queue = DispatchQueue(label: "castlink.signal")

    public init(prefix: String = "") {
        self.prefix = prefix
    }

    public func post(_ name: String) {
        notify_post(prefix + name)
    }

    /// 注册在这个函数返回之前完成：拿到流之后再发的通知都收得到。
    /// 注册失败（系统的通知服务拒绝）时返回一条立刻结束的流。
    ///
    /// 退订有两种方式，都会把系统里的注册撤掉：取消正在消费这条流的任务；或者把流丢掉（哪怕一次都没取过）。
    public func signals(named name: String) -> AsyncStream<Void> {
        let subscription = Subscription()
        subscription.register(prefix + name, on: queue)
        // 流攥着订阅；流没了订阅跟着没，析构时撤注册。通知的回调只弱引用订阅，不会反过来把它留住。
        return AsyncStream(unfolding: { await subscription.next() }, onCancel: { subscription.end() })
    }

    /// 这个进程里此刻还留在系统里的注册数（本适配器建的）。退订干净的话会回到订阅之前的数；测试与排查用。
    public static var activeRegistrations: Int { Subscription.live.value }

    /// 一条流背后的状态：系统里的那个注册，加上「有没有还没取走的信号」。
    private final class Subscription: @unchecked Sendable {
        static let live = Counter()

        private enum Answer {
            case signal
            case ended
            case wait
        }

        private let lock = NSLock()
        private var token: Int32 = NOTIFY_TOKEN_INVALID
        /// 对方来不及取时连发多次，只记「有」：合成一次。
        private var pending = false
        private var ended = false
        private var waiters: [CheckedContinuation<Void?, Never>] = []

        func register(_ name: String, on queue: DispatchQueue) {
            var registered: Int32 = NOTIFY_TOKEN_INVALID
            let status = notify_register_dispatch(name, &registered, queue) { [weak self] _ in
                self?.signal()
            }
            guard status == NOTIFY_STATUS_OK else { return end() }
            Self.live.add(1)
            lock.withLock { token = registered }
        }

        private func signal() {
            let waiter: CheckedContinuation<Void?, Never>? = lock.withLock {
                guard !ended else { return nil }
                if waiters.isEmpty {
                    pending = true
                    return nil
                }
                return waiters.removeFirst()
            }
            waiter?.resume(returning: ())
        }

        /// 下一个信号；订阅结束了返回 nil。
        func next() async -> Void? {
            await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void?, Never>) in
                    let answer: Answer = lock.withLock {
                        if ended { return .ended }
                        if pending {
                            pending = false
                            return .signal
                        }
                        waiters.append(continuation)
                        return .wait
                    }
                    switch answer {
                    case .signal: continuation.resume(returning: ())
                    case .ended: continuation.resume(returning: nil)
                    case .wait: break
                    }
                }
            } onCancel: {
                end()
            }
        }

        func end() {
            let waiting: [CheckedContinuation<Void?, Never>] = lock.withLock {
                ended = true
                defer { waiters = [] }
                return waiters
            }
            unregister()
            for waiter in waiting { waiter.resume(returning: nil) }
        }

        private func unregister() {
            let registered: Int32 = lock.withLock {
                defer { token = NOTIFY_TOKEN_INVALID }
                return token
            }
            guard registered != NOTIFY_TOKEN_INVALID else { return }
            notify_cancel(registered)
            Self.live.add(-1)
        }

        deinit { unregister() }
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var value: Int { lock.withLock { count } }
        func add(_ delta: Int) { lock.withLock { count += delta } }
    }
}
#endif
