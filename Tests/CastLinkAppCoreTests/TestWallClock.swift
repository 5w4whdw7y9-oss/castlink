import CastLinkAppCore
import Foundation

/// 用例自己拨的墙上的钟（接到 `CastEnvironment.wallClock`）。
///
/// 「重开 App」的用例拿它把重开摆到人工断开的十分钟之后：点了停止、十分钟之内重开是不自动连的
/// （`CastController.idleLongEnoughToRearm`；那一条自己的用例在 `CastControllerAutoConnectAfterStopTests`）。
final class TestWallClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_800_000_000)

    var now: Date { lock.withLock { current } }

    func advance(minutes: Double) { lock.withLock { current += minutes * 60 } }

    /// 过了十分钟多一点：之前的人工断开不再按着。
    func passTheTenMinutesAfterAManualDisconnect() {
        advance(minutes: Double(CastController.idleLongEnoughToRearm.nanos) / 60_000_000_000 + 1)
    }
}
