import CastLinkPorts
import Simulation
import XCTest

extension VirtualClock {
    /// 车机把会话断掉之后等它重连上（或者重连之后的那件事）。接着真的协议栈的那几个台子里重连前的退避配成了
    /// 0——闹钟照挂，钟不动它不响：记号之后每挂上一只 0 长的就让它响一只（拨「0」，钟的读数不动），直到条件
    /// 成立，最多 `limit` 只（重连的额度是 4 次）。别的闹钟（判活、晚关、接收端等手机回来）一只都不动。
    ///
    /// 原来是 `waitUntil` 的条件里每看一眼拨 1 毫秒，不封顶。
    /// - Parameter mark: 断之前钟上的记号（`scheduledCount`）。
    func firingZeroBackoffs(
        since mark: Int, _ what: String, upTo limit: Int = 8, file: StaticString = #filePath,
        line: UInt = #line, until condition: @Sendable () async -> Bool
    ) async throws {
        let outcome = await passing([.milliseconds(0)], since: mark, upTo: limit, until: condition)
        guard !outcome.reached else { return }
        XCTFail(
            "等待超时（30s）：\(what)。让 \(outcome.passed.count) 只 0 长的闹钟响过。"
                + VirtualClock.describeLiveClocks(),
            file: file, line: line)
        throw WaitTimeout(description: what)
    }

    /// 接着真的协议栈的那几个台子开投、等画面时「边等边让钟慢慢走」：`waitUntil` 的条件里每看一眼 `next()` 一下，
    /// 一下 1 毫秒，一共最多走 3 秒就停（`BoundedSteps`）。
    ///
    /// 为什么要走：这几处单跑不拨钟多半也过，可没有证到「哪一种先后都用不着钟」——重连前的退避是 0 长的闹钟
    /// （钟不动它不响），接收端里还有关键帧先没发、满 1 秒补发的那一只，轮到哪一种看两头谁先到。走法照原来的，
    /// 只把顶写明。为什么这么慢、为什么封在 3 秒：亿连判活最短的门槛是 4.4 秒（控制口），
    /// 钟在一次等待里走过它，接收端就重建画面口、假车机跟着多发一组回传（红过，见 `BoundedSteps` 开头）。
    /// 封的是一次等待；一条用例里连着几次等待、中间车机一直没出声的话，加起来还是过得去——那是用例该自己看住的。
    ///
    /// 原来是条件里直接 `clock.advance(by: .milliseconds(1))`，不封顶，靠「走到 4.4 秒要看四千多眼、真时间二十秒
    /// 开外，离等待自己的 30 秒也不远了」兜着；现在把顶写明。走满了条件还不成立，等的就不是钟能带来的——留给
    /// `waitUntil` 自己超时，失败信息里钟的读数停在上限上。
    ///
    /// 新用例先说得出要过哪一只就别用这个：`advance(past:armedSince:)`（正好那一只）、`passing(_:since:upTo:until:)`
    /// （点了名的那几种）、上面的 `firingZeroBackoffs`（断了之后等重连）。
    func slowDrift() -> BoundedSteps { steps(of: .milliseconds(1), upTo: .seconds(3)) }
}
