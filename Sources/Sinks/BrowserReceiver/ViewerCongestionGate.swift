import Foundation

/// 单个观众的拥塞判定（纯状态机：无 I/O、无时钟，积压与时间都由调用方给）。
///
/// 每来一帧媒体问它一次「这一帧怎么办」。它看两个量：这个观众**还没发出去的字节数**（排队的 + 已交给
/// 网络但没写完的那一条），以及**已经发完的消息条数**（它在涨，说明对端确实在收）。
///
/// - 积压超过 `highWater`：判拥塞。排着队的旧画面发出去也没意义，调用方清掉；之后的画面也不发。
/// - 拥塞期间等对端消化：积压降到 `lowWater` 以下、**而且**期间确实发完过东西，才恢复。只看积压不行——
///   清掉旧画面后积压本来就小，一个完全不收数据的观众会反复「恢复 → 要关键帧 → 再堵」。
/// - 积压是 **0**（没有排队的，也没有在途的）时直接恢复：已经没有任何东西等对端收了，再等下去等不来
///   「发完一条」。判拥塞的那一刻若发送任务还没来得及取走任何消息（一批大帧瞬间涌到），就是这种情形。
/// - 拥塞期间对端连续 `stalledTimeoutMicros` 一条都没收完：断开（多半是半死的连接）。收得慢但一直在收的不踢。
struct ViewerCongestionGate: Sendable {
    enum Verdict: Equatable, Sendable {
        /// 正常：发。
        case admit
        /// 刚判拥塞：这一帧不发，并清掉排队中的旧画面。
        case overflow
        /// 仍在拥塞：这一帧不发。
        case drop
        /// 对端消化完了：恢复。中间丢过帧，调用方要从关键帧重新接上（这一帧若不是关键帧也不发）。
        case resume
        /// 对端长时间一点都没收：断开这个观众。
        case abort
    }

    /// 约 1~2 秒的 1080p 画面；再攒只会更旧。
    static let highWater = 1 << 20
    static let lowWater = 64 << 10
    static let stalledTimeoutMicros: Double = 10_000_000

    private(set) var congested = false
    /// 进入拥塞的次数。
    private(set) var episodes = 0
    private var completedAtOnset = 0
    /// 最近一次看到「又发完了一条」时的条数与时刻。
    private var lastCompleted = 0
    private var lastProgressMicros: Double = 0

    mutating func onMedia(pendingBytes: Int, completedSends: Int, nowMicros: Double) -> Verdict {
        guard congested else {
            guard pendingBytes > Self.highWater else { return .admit }
            congested = true
            episodes += 1
            completedAtOnset = completedSends
            lastCompleted = completedSends
            lastProgressMicros = nowMicros
            return .overflow
        }
        if completedSends != lastCompleted {
            lastCompleted = completedSends
            lastProgressMicros = nowMicros
        }
        let consumedSomething = completedSends > completedAtOnset
        if pendingBytes == 0 || (consumedSomething && pendingBytes <= Self.lowWater) {
            congested = false
            return .resume
        }
        if nowMicros - lastProgressMicros > Self.stalledTimeoutMicros { return .abort }
        return .drop
    }
}
