import CastLinkPorts
import Foundation

/// 边等边拨的钟，拨到上限就不再拨（`VirtualClock.steps(of:upTo:)`）。
///
/// 用例等一件「钟走到了才会发生、发生之后还要各方转几圈才看得见」的事，顺手的写法是在 `waitUntil` 的条件里每看
/// 一眼拨一拍。不封顶的话，钟走多远看的是机器忙不忙：`waitUntil` 平常 5 毫秒看一眼，每眼拨 250 毫秒就是比真
/// 时间快 50 倍——条件晚成立 120 毫秒，钟已经过了 6 秒；快的等待（`CASTLINK_FAST_WAIT=1`）头 16 眼不睡，起手
/// 就是 16 拍。被测的东西里别的定时器（判活、重连、补发）跟着到点，用例看到的就不是它要看的那件事了：
/// `CarPlayDayNightThroughControllerTests` 等「稳住」的 1 秒时把钟拨过了亿连判活的 6 秒，接收端重建画面口，
/// 假车机跟着多发一组回传，快等、4 路挤着 1200 遍红 3 遍。
///
/// 用它：先说这件事最多要钟走多久（「稳住」1 秒，就给 1 秒多一拍），条件里每看一眼 `next()` 一下，走满就停。
/// 走满了条件还不成立，等的就不是钟能带来的——留给 `waitUntil` 自己超时，失败信息里钟的读数停在上限上。
///
/// ```swift
/// let steps = clock.steps(of: .milliseconds(250), upTo: .milliseconds(1_250))
/// try await waitUntil("手机换成浅色，车载界面收到白天") {
///     steps.next()
///     return call.nightModes == [true, false]
/// }
/// ```
///
/// 知道正好要走多久、中间不用停的，不用它：先 `advance(by:)` 走够，再等。
public final class BoundedSteps: @unchecked Sendable {
    private let clock: VirtualClock
    private let stride: Int64
    private let limit: Int64
    private let lock = NSLock()
    private var walked: Int64 = 0

    fileprivate init(_ clock: VirtualClock, stride: TimeSpan, limit: TimeSpan) {
        self.clock = clock
        self.stride = max(0, stride.nanos)
        self.limit = max(0, limit.nanos)
    }

    /// 再走一拍；离上限不足一拍的走到上限为止，已经走满的不走。返回这一下钟动没动。
    @discardableResult
    public func next() -> Bool {
        let step = lock.withLock { () -> Int64 in
            let step = min(stride, limit - walked)
            walked += step
            return step
        }
        guard step > 0 else { return false }
        // 拨钟在锁外面：到点的回调是在拨钟的这个线程上当场跑的。
        clock.advance(by: TimeSpan(nanos: step))
        return true
    }

    /// 到现在一共走了多久。
    public var walkedSoFar: TimeSpan { TimeSpan(nanos: lock.withLock { walked }) }

    /// 是不是已经走满上限（再 `next()` 钟也不动了）。
    public var isSpent: Bool { lock.withLock { walked >= limit } }
}

extension VirtualClock {
    /// 边等边拨、拨到 `limit` 就停的拨法：每 `next()` 一下走 `stride`（见 `BoundedSteps`）。
    public func steps(of stride: TimeSpan, upTo limit: TimeSpan) -> BoundedSteps {
        BoundedSteps(self, stride: stride, limit: limit)
    }
}
