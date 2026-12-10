import CastLinkCore
import CastLinkPorts
import Foundation

/// 投屏期间不让 App 在后台被系统挂起（「保活」）。
///
/// 手机一锁屏、或者用户切去别的 App，系统大约十秒后就把我们挂起：监听口没人接，投屏就断了。车上用的时候
/// 屏幕一定会灭，所以投着的那一段要有东西让系统别挂起我们。怎么保活（比如循环播一段静音）、被打断了怎么
/// 恢复、用户把它关了怎么办，都是实现的一方的事；控制器只在下面四个时刻叫它。
///
/// 不接（`CastEnvironment.keepAlive` 为 nil）就什么都不调，和没有这回事一样。
///
/// 两边各守的：
/// - 实现的一方：三个方法都要很快返回。叫它们的那个任务不会被取消，所以不要等取消来收场。
/// - 控制器：按事情发生的先后一个一个叫，前一个返回了才叫下一个——不会同时进来两个，也不会「后开始的
///   那一次先到」。所以一个方法卡住不返回，后面的时刻就都送不到了。
/// - 控制器：一次投屏开始时等 `castWillStart()` 返回再去连接收端，但最多等两秒（到点记一笔
///   `cast.keepalive.slow`、接着投）；用户点停止不等它。
public protocol CastKeepAlive: Sendable {
    /// 一次投屏要开始了：接收端还没连、内容源还没起。这时 App 几乎总在前台（用户刚点的投屏）；
    /// 少见的例外是点完马上切走，那一次控制器会紧接着再叫 `appDidEnterBackgroundWhileCasting()`。
    /// 车机换了画面布局、控制器自己把这一次停了重来的时候不再叫（那中间一直算在投）。
    func castWillStart() async
    /// 没有在投的了：用户停的、失败了、内容自己结束了，都算。
    func castDidEnd() async
    /// App 进后台了，而且正投着。没在保活的话再试一次。返回现在保没保着。
    func appDidEnterBackgroundWhileCasting() async -> Bool
    /// App 回到前台了，而且正投着。在后台被打断过、没恢复的，这时候恢复（切去相机扫码、被语音打断之后回来：
    /// 系统常常不补发「打断结束」，不叫这一声的话紧接着再锁屏就保不住了）。
    func appWillEnterForegroundWhileCasting() async
}

/// 把上面四个时刻按控制器定下的先后一个一个送给保活：前一个办完才送下一个。
///
/// 控制器是在自己改状态的那一刻（同步地）把事情排进来的，所以排的先后就是事情发生的先后。各起各的任务去
/// 叫的话没有这个保证——「上一次结束」可能排到「下一次开始」的后面，结果是正投着而保活被停掉了。
final class KeepAliveLane: Sendable {
    private typealias Command = @Sendable (any CastKeepAlive) async -> Void
    private let commands: AsyncStream<Command>.Continuation

    init(_ keepAlive: any CastKeepAlive) {
        let (stream, continuation) = AsyncStream<Command>.makeStream()
        commands = continuation
        Task {
            for await command in stream { await command(keepAlive) }
        }
    }

    deinit {
        commands.finish()
    }

    /// 排上「要开始了」。返回的流在保活那一头办完时结束：这一次投屏等它结束再往下走
    /// （`for await _ in …`；等的那个任务被取消时也结束，所以停止不会被保活拖住）。
    func castWillStart() -> AsyncStream<Never> {
        let (ready, signal) = AsyncStream<Never>.makeStream()
        commands.yield { keepAlive in
            await keepAlive.castWillStart()
            signal.finish()
        }
        return ready
    }

    func castDidEnd() {
        commands.yield { await $0.castDidEnd() }
    }

    /// 排上「进后台了、正投着」；保活答了之后把答案交给 `report`。
    func appDidEnterBackgroundWhileCasting(_ report: @escaping @Sendable (Bool) -> Void) {
        commands.yield { keepAlive in
            report(await keepAlive.appDidEnterBackgroundWhileCasting())
        }
    }

    func appWillEnterForegroundWhileCasting() {
        commands.yield { await $0.appWillEnterForegroundWhileCasting() }
    }
}
