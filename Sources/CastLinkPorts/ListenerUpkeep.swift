import Foundation

/// 监听口就绪之后又出状况时怎么办的规矩（系统网络框架那一种适配器用）。
///
/// 系统的监听器有三种要管的状态：就绪、在等网络、坏了。就绪之前出任何状况都是「没开起来」，当场报给
/// `listen` 的调用方。就绪之后：
/// - **在等网络**（本机一时没有可用的网络，系统说它自己会回到就绪）：不当场关——关了这个口就永远没了，
///   拿着它的人只看到连接流悄悄结束。给它 `grace` 这么久；回来了接着用，没回来才关。
/// - **坏了**：系统不会自己恢复，关掉；连接流结束，由拿着它的人重新监听。
/// 两种都记一笔，实车记录里才看得出监听口是不是在 App 被挂起之后没了。
///
/// 宽限的闹钟睡过头了（进程被冻过）就不在到点的那一下作废：
/// 进程冻着的时候钟照走，网在这期间回来了的话，系统那句「就绪了」要等醒来之后才送得到，闹钟却一醒就到点，
/// 多半抢在前头。所以到点时调用的人要说这只闹钟晚没晚（`Overslept`，各层同一个门槛）：晚了，就再给
/// `Overslept.slack` 这么久清醒的时间。每一只闹钟各看自己晚没晚；准时到点的照常作废。
public struct ListenerUpkeep: Sendable, Equatable {
    /// 就绪之后在等网络，最多等这么久。
    public static let grace = TimeSpan.seconds(10)

    public enum Event: Sendable, Equatable {
        case ready
        case waiting
        case failed
        /// 第 `ticket` 次「在等网络」的宽限到点了。`overslept`：这只闹钟比该响的时刻晚了 `Overslept.slack`
        /// 以上（进程被冻过）。
        case graceOver(ticket: Int, overslept: Bool)
    }

    public enum Action: Sendable, Equatable {
        /// 头一次就绪：监听开起来了。
        case started
        /// 就绪之前就出了状况：没开起来。
        case startupFailed
        /// 停止监听（连接流随之结束）。带的是「监听口自己没了」的那一种；没开起来的那一次不带。
        case stop(TransportListenerLoss?)
        /// 过 `after` 之后报一次 `graceOver(ticket:…)`。
        case armGrace(ticket: Int, after: TimeSpan)
        /// 记一笔：`waiting` 就绪之后在等网络、`recovered` 等回来了、`gaveUp` 宽限到点还没回来、
        /// `failed` 就绪之后坏了、`overslept` 宽限的闹钟睡过头了、这一下没作废。
        case note(String)
    }

    private var startedUp = false
    private var waitingTicket: Int?
    private var tickets = 0

    public init() {}

    public mutating func handle(_ event: Event) -> [Action] {
        switch event {
        case .ready:
            guard startedUp else {
                startedUp = true
                return [.started]
            }
            guard waitingTicket != nil else { return [] }
            waitingTicket = nil
            return [.note("recovered")]
        case .waiting:
            guard startedUp else { return [.startupFailed, .stop(nil)] }
            guard waitingTicket == nil else { return [] }
            tickets += 1
            waitingTicket = tickets
            return [.note("waiting"), .armGrace(ticket: tickets, after: Self.grace)]
        case .failed:
            guard startedUp else { return [.startupFailed, .stop(nil)] }
            waitingTicket = nil
            return [.note("failed"), .stop(.failed)]
        case .graceOver(let ticket, let overslept):
            guard waitingTicket == ticket else { return [] }
            if overslept {
                // 还是这一次等待、同一张票：再给一小段清醒的时间，让那句「就绪了」有机会送到。
                return [.note("overslept"), .armGrace(ticket: ticket, after: Overslept.slack)]
            }
            waitingTicket = nil
            return [.note("gaveUp"), .stop(.gaveUpWaiting)]
        }
    }
}
