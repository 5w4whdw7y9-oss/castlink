import Foundation

/// 发送看门狗的规矩（系统网络框架那一种传输适配器用）：有块在途、而 `stall` 这么久一块都没处理完——对端
/// 不收，判这条连接死。时刻都由调用的人给，这里不读钟、不排闹钟。
///
/// 「处理完了」是系统回调告诉我们的。进程被系统冻住的时候（锁屏接电话保活断了、切去别的 App），块其实早交给
/// 系统发出去了，是回调没机会跑；钟却照常走。醒来那一刻看门狗的闹钟和那些回调排在同一条队列上，谁先不一定。
/// 闹钟先到的话，「没进展」算出来就是冻住的时长——以前就这样把一条好连接收了。
/// 现在：闹钟认出自己睡过头了（`Overslept`，各层同一个门槛），而且这一下本来要判死，
/// 就不判，过 `Overslept.slack` 再看一次——排着的回调这一小段里早跑完了。再看时还是没进展，照常判。
public struct SendStallWatch: Sendable {
    public enum Verdict: Sendable, Equatable {
        /// 没有块在途：不用再看了（下一次交块时重新排）。
        case idle
        /// 过这么久再看一次。
        case lookAgain(after: TimeSpan)
        /// 这只闹钟睡过头了（晚了 `late`），按钟算已经 `quiet` 没进展、本来要判死：这一下不判，过 `after` 再看。
        case overslept(late: TimeSpan, quiet: TimeSpan, after: TimeSpan)
        /// 对端不收：把连接收掉。`quiet` 是多久没有一块处理完。
        case dead(quiet: TimeSpan)
    }

    /// 多久没进展算对端不收。
    public let stall: TimeSpan
    /// 交给系统、还没说处理完的块数。
    public private(set) var inFlight = 0
    private var lastProgress = Instant(nanos: 0)
    /// 闹钟排着没有、该几点响。
    private var due: Instant?

    public init(stall: TimeSpan) {
        self.stall = stall
    }

    /// 又交了 `chunks` 块。闹钟没排着的话返回「过多久响」，调用的人去排；排着就返回 nil。
    public mutating func enqueued(_ chunks: Int, at now: Instant) -> TimeSpan? {
        if inFlight == 0 { lastProgress = now }
        inFlight += chunks
        guard due == nil else { return nil }
        due = now.adding(stall)
        return stall
    }

    /// 系统说有一块处理完了。
    public mutating func processed(at now: Instant) {
        inFlight -= 1
        lastProgress = now
    }

    /// 闹钟响了，可连接还在连（块是连上之前交的）：过 `stall` 再看。
    public mutating func stillConnecting(at now: Instant) -> TimeSpan {
        due = now.adding(stall)
        return stall
    }

    /// 闹钟响了，连接已经不在：不用再看。
    public mutating func closed() {
        due = nil
    }

    /// 闹钟响了，连接连着。
    public mutating func fired(at now: Instant) -> Verdict {
        guard inFlight > 0 else {
            due = nil
            return .idle
        }
        let quiet = TimeSpan(nanos: now.nanos &- lastProgress.nanos)
        guard quiet >= stall else {
            let wait = TimeSpan(nanos: stall.nanos - quiet.nanos)
            due = now.adding(wait)
            return .lookAgain(after: wait)
        }
        // 本来要判了。这只闹钟要是睡过头了，「没进展」里混着我们自己被冻住的那一段：不判，等排着的回调跑完再看。
        if let due, let late = Overslept.lateness(due: due, now: now) {
            self.due = now.adding(Overslept.slack)
            return .overslept(late: late, quiet: quiet, after: Overslept.slack)
        }
        return .dead(quiet: quiet)
    }
}
