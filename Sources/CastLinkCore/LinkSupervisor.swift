import CastLinkPorts

/// 重连编排的纯状态机（无 I/O、无时钟）：把「只在 send 报错时重连」升级为显式状态机，
/// 主动响应链路通断、并处理重连时「旧监听端口未释放」的竞态。
///
/// 两点工程上的做法，做成协议无关、可确定性单测：
/// - 链路（热点）掉线立即进入 `waitingForLink`，恢复再连，而不是干等 socket 超时；
/// - 重连时若旧监听端口尚未释放（`listenerRefused`），退避重试而非直接判失败。
///
/// 自身不执行副作用，只把决策吐成 `Action`，由上层（真实/仿真 Adapter）去 connect/退避/拆除。
public struct LinkSupervisor: Sendable, Equatable {
    public enum State: Sendable, Equatable {
        case idle
        case connecting(attempt: Int)
        case streaming
        case retrying(attempt: Int)
        case waitingForLink
        case waitingListenerRelease(attempt: Int)
        case failed(String)
    }

    public enum Event: Sendable, Equatable {
        case start
        case linkUp
        case linkDown
        case connected
        case sessionEnded
        case sessionFailed(String)
        case listenerRefused
        case retryElapsed
    }

    public enum Action: Sendable, Equatable {
        case connect
        case scheduleRetry(TimeSpan)
        case teardown
        case giveUp(String)
    }

    public let maxAttempts: Int
    public let backoff: TimeSpan
    public private(set) var state: State = .idle

    public init(maxAttempts: Int = 3, backoff: TimeSpan = .milliseconds(200)) {
        self.maxAttempts = max(1, maxAttempts)
        self.backoff = backoff
    }

    /// 吃一个事件，推进状态并返回待执行的副作用。未定义的组合按「忽略」处理。
    @discardableResult
    public mutating func handle(_ event: Event) -> [Action] {
        switch (state, event) {
        case (.idle, .start), (.failed, .start):
            state = .connecting(attempt: 1)
            return [.connect]
        case (.idle, .linkDown):
            state = .waitingForLink
            return []

        case (.connecting, .connected):
            state = .streaming
            return []
        case (.connecting(let n), .sessionFailed(let reason)):
            if n >= maxAttempts {
                state = .failed(reason)
                return [.giveUp(reason)]
            }
            state = .retrying(attempt: n)
            return [.scheduleRetry(backoff)]
        case (.connecting(let n), .listenerRefused):
            if n >= maxAttempts {
                state = .failed("listener busy")
                return [.giveUp("listener busy")]
            }
            state = .waitingListenerRelease(attempt: n)
            return [.scheduleRetry(backoff)]
        case (.connecting, .linkDown):
            state = .waitingForLink
            return [.teardown]

        case (.streaming, .sessionEnded):
            state = .idle
            return [.teardown]
        case (.streaming, .sessionFailed):
            state = .retrying(attempt: 1)
            return [.teardown, .scheduleRetry(backoff)]
        case (.streaming, .linkDown):
            state = .waitingForLink
            return [.teardown]

        case (.retrying(let n), .retryElapsed):
            state = .connecting(attempt: n + 1)
            return [.connect]
        case (.retrying, .linkDown):
            state = .waitingForLink
            return []

        case (.waitingListenerRelease(let n), .retryElapsed):
            state = .connecting(attempt: n + 1)
            return [.connect]
        case (.waitingListenerRelease, .linkDown):
            state = .waitingForLink
            return []

        case (.waitingForLink, .linkUp):
            state = .connecting(attempt: 1)
            return [.connect]

        default:
            return []
        }
    }
}
