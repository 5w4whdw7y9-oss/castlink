import CastLinkCore
import CastLinkPorts
import EasyConnSink
import Simulation
import XCTest

@testable import CastLinkAppCore

/// 用例拨钟的几个固定走法：都是「先等被测代码把那只闹钟挂上，再正好拨过它」（`VirtualClock.newTimer`）。
///
/// 代替「等的条件里每看一眼拨一拍」：那样钟走多远看的是机器忙不忙（`BoundedSteps` 开头的说明）——条件晚成立
/// 一会儿，钟已经多走了几秒，别的定时器（判活、时限、下一次退避）跟着到点，用例看到的就不是它要看的那件事了。
/// 记号（`scheduledCount`）一律取在「会让它去挂那只闹钟的那一步」之前。
extension VirtualClock {
    /// 等 `mark` 之后挂上的那只正好还剩 `span` 的闹钟，然后正好拨过它。
    /// - Returns: 拨之前钟上的记号——被它叫醒的那一位接着挂下一只的，拿这个记号去等。
    @discardableResult
    func pass(
        _ span: TimeSpan, armedSince mark: Int, _ what: String, file: StaticString = #filePath,
        line: UInt = #line
    ) async -> Int {
        let passed = await advance(past: span, armedSince: mark)
        XCTAssertTrue(passed.armed, "\(what)：那只闹钟挂上了", file: file, line: line)
        // 没等到的也照旧拨过去：后面等的那件事八成也等不到，让它在那一句上红，说得出等的是什么。
        if !passed.armed { advance(by: span) }
        return passed.mark
    }

    /// 重连一次次都连不上，直到额度用完：每一次失败之后的退避挂上了，就正好拨过它。和编排器算的一样
    /// （`SessionCoordinator.delay`）：从 `backoff` 起每失败一次翻一倍、到 `maxBackoff` 封顶，一共
    /// `maxReconnects` 只——再失败一次就不等了，这一次投屏到此为止。
    /// - Parameter first: 从第几次失败的退避拨起（前面几只已经由别处拨过的，不从 1 起）。
    func passEveryBackoff(
        of policy: ReconnectPolicy = ReconnectPolicy(), since mark: Int, from first: Int = 1,
        file: StaticString = #filePath, line: UInt = #line
    ) async {
        var mark = mark
        guard first <= policy.maxReconnects else { return }
        for failures in first...policy.maxReconnects {
            let nap = Self.backoff(of: policy, afterFailures: failures)
            mark = await pass(nap, armedSince: mark, "第 \(failures) 次失败之后的退避", file: file, line: line)
        }
    }

    /// 连续失败了 `failures` 次之后，重连前退避多久。
    static func backoff(of policy: ReconnectPolicy, afterFailures failures: Int) -> TimeSpan {
        let doublings = min(max(0, failures - 1), 30)
        let factor = Int64(1) << Int64(doublings)
        let (scaled, overflow) = policy.backoff.nanos.multipliedReportingOverflow(by: factor)
        return TimeSpan(nanos: overflow ? policy.maxBackoff.nanos : min(scaled, policy.maxBackoff.nanos))
    }
}

/// 控制器里按钟等的那几个时限。控制器自己的常量不公开；不带 `@testable` 的用例文件经这里拿，拨钟时说得出
/// 拨的是哪一只。
enum ControllerLimits {
    /// 内容源自己结束了，问它为什么，只等这么久。
    static let sourceEndingAnswer = CastController.sourceEndingAnswerLimit
    /// 保活迟迟起不来，开投只等它这么久。
    static let keepAliveStart = CastController.keepAliveStartLimit
    /// 出过画面之后接收端再没连回来，等这么久就收场。
    static let receiverReturn = CastController.receiverReturnLimit
    /// 蓝牙一键开投：等手机连上车机的 Wi‑Fi，最多这么久。
    static let bluetoothJoin = CastController.bluetoothJoinLimit
    /// 给人看的实时状态，每隔这么久出一份。
    static let liveStatsInterval = CastController.liveStatsInterval
}

extension World {
    /// 再去连同一台车机之前，亿连宿要等满对它的冷却（`EasyConnReverseSink.defaultInviteCooldown`：车机断开后的
    /// 一小会儿里不执行邀请）。上一条会话在这只钟上刚收尾、钟还没动过的时候，再连它的那一下会挂上这只闹钟：
    /// 等它挂上，正好拨过它。`mark` 取在让它再去连的那一步之前。
    ///
    /// 上一条会话收尾之后钟已经走过这么久的（用例自己拨过），没有这只闹钟，别叫它。
    func passTheInviteCooldown(since mark: Int, file: StaticString = #filePath, line: UInt = #line) async {
        guard let cooldown = EasyConnReverseSink.defaultInviteCooldown else { return }
        await clock.pass(cooldown, armedSince: mark, "亿连宿在等对同一台车机的冷却", file: file, line: line)
    }
}
