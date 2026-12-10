import CastLinkCore
import Foundation

/// 会话里「在锁里定下来、出了锁再去办」的两步之间，留的有名字的空当。
///
/// 这个宿里这样的两步不少（判活判了之后去关口、车机新连上来之后去问「画面回来了吗」……）。两步之间
/// 别的任务插进来时次序对不对，平时靠调度凑巧才撞得到——限核全量里千分之一上下，撞到了也难重放。
/// 在这些地方调一下 `Interleaving.at(.某处)`：
/// - 平时什么都不做；发布构建里整个编译掉。它只让先后次序能被撑开，不改次序本身。
/// - 设了环境变量 `CASTLINK_INTERLEAVE=种子[:最多停几微秒]`（默认 300）：每走到一处，按种子随机停
///   0 到那么多微秒。用 `Tools/ci/stretch-gaps.sh` 按不同种子连跑现有用例，可暴露锁外步骤间的竞态次序问题。
/// - 用例可以装自己的（`install`）：在指定的一处停住、等放行，把某一种先后次序做成确定的。
///
/// 这个办法最早就写在这里；公用的那一半后来提到了 `CastLinkCore` 的 `GapStretcher`（车载界面的接收端也用），
/// 这里留下的是「哪些地方、叫什么名字」。换过去的时候停法一个数没变（`EasyConnInterleavingTests` 里钉着）。
enum Interleaving {
    /// 空当在哪。名字说的是「刚做完什么」。
    enum Gap: String, CaseIterable, Sendable {
        /// 判活评完一次，出了锁，还没照着结果动手（`act(on:)`）。
        case livenessJudged
        /// 「只重建画面」记了一笔，还没去关那两条口。
        case rebuildNoted
        /// 关口的任务起来了，还没关控制口。
        case rebuildClosing
        /// 控制口关了，还没关视频口。
        case rebuildControlClosed
        /// 控制口或视频口的读循环到头，在锁里定了怎么办，还没去办。
        case channelEndJudged
        /// 一段「等画面回来」开始了，还没排定时器。
        case mirrorWaitBegun
        /// 等画面回来等过了「告知」的时刻，在锁里记下了，还没排剩下那一段的定时器、没往上报。
        case waitNoticeJudged
        /// 等画面回来的时限到点、定时器的回调开始跑了，还没进锁去看这一段等待还作不作数。
        case waitExpiryDue
        /// 等画面回来等满了，在锁里连同「会话判失败」一起定了，还没记那一笔、没收尾。
        case waitExpiryJudged
        /// 车机说「已到后台」，在锁里记下了，还没撤定时器、没往上报。
        case backgroundJudged
        /// 车机说「回到前台」，在锁里定了怎么办，还没去办。
        case foregroundJudged
        /// 新的控制口在锁里换上了、按着的手指放开了，旧的还没关。
        case controlSwapped
        /// 新的控制口的读循环起来了，还没去问「画面回来了吗」。
        case controlReading
        /// 新的视频口在锁里记下了，旧的还没关。
        case videoSwapped
        /// 旧的视频连接从通道上放下了，新的还没接上。
        case videoDetached
        /// 新的视频连接接上通道了，还没算「视频口连着」。
        case videoAttached
        /// 新的视频口的读循环起来了，还没去问「画面回来了吗」。
        case videoReading
        /// 「画面回来了吗」在锁里有了答案，还没去办。
        case returnJudged
        /// 画面回来了，向源要过新的关键帧了，上一个关键帧从缓存里取出来了、还没交给视频通道。
        case returnPriming
        /// 画面回来了、上一个关键帧补发了，还没记那一笔、没往上报。
        case returnPrimed
        /// 会话判了失败，出了锁，还没收尾。
        case failureJudged
        /// 一帧画面过了「车机在不在投屏页面」那一关，还没过「收不收」那一关。
        case videoAllowed
        /// 一帧画面过了「收不收」那一关，还没交给视频通道。
        case videoAdmitted
        /// 车机的一次视频配置在锁里落定了，队里旧尺寸的帧还没清、还没应答。
        case formatJudged
        /// 队里旧尺寸的帧清掉了，还没应答车机。
        case formatAnswering
        /// 发令的任务取到了一条车机麦克风的开录 / 停录，还没往车机发。
        case microphoneCommandTaken

        /// 每帧画面都要过的那几处。
        static let perFrame: Set<Gap> = [.videoAllowed, .videoAdmitted]
    }

    #if DEBUG
    /// 走到一处时做什么（叫谁、按种子停多久、读环境变量）用的是各模块公用的那一份。
    static let stretcher = GapStretcher<Gap>(gaps: Gap.allCases, perItem: Gap.perFrame)

    /// 走到一处空当时叫的东西。在被测代码的线程上同步叫：要撑开就在里面停。
    typealias Visitor = GapStretcher<Gap>.Visitor

    /// 换一个（nil 是不要了），返回之前装着的。进程里只有一个：用例用完要把之前的装回去。
    @discardableResult
    static func install(_ new: Visitor?) -> Visitor? { stretcher.install(new) }

    /// 每帧画面都要过的那几处最多停多久（见 `pauseMicros`）。
    static let perFrameMostMicros = GapStretching.perItemMostMicros

    /// 每走到一处，按种子随机停一会儿（见 `pauseMicros`）。
    static func noise(seed: UInt64, mostMicros: UInt64) -> Visitor {
        stretcher.noise(seed: seed, mostMicros: mostMicros)
    }

    /// 第 `visit` 次走到 `gap` 时停多少微秒：一半的时候不停，另一半停 0 到 `mostMicros` 之间。只看
    /// 「种子、哪一处、第几次走到这一处」——同样的种子，同一处的第 N 次停得一样久，和别的线程走得快慢
    /// 无关。（线程怎么调度仍然不归它管，所以同一个种子不保证每次都撞出同一种先后；要确定的先后，用例
    /// 自己装一个在指定的空当上停住的。）
    ///
    /// 每帧画面都要过的那几处（`Gap.perFrame`）最多只停 `perFrameMostMicros`：帧是一帧接一帧送的，这几处
    /// 停得久，后面的帧全跟着晚，变成整条画面慢下来，而不是「某一帧正好卡在某件事的前后」。要撑开的是
    /// 后者；别处照 `mostMicros` 停，够让别的事落到一帧的前后。
    static func pauseMicros(seed: UInt64, gap: Gap, visit: UInt64, mostMicros: UInt64) -> UInt64 {
        stretcher.pauseMicros(seed: seed, gap: gap, visit: visit, mostMicros: mostMicros)
    }
    #endif

    @inline(__always)
    static func at(_ gap: @autoclosure () -> Gap) {
        #if DEBUG
        stretcher.visit(gap())
        #endif
    }
}
