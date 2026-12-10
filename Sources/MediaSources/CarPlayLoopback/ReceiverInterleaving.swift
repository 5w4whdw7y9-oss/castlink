import CastLinkCore
import Foundation

/// 车载界面的接收端里「定下来」和「去办」两步之间留的有名字的空当（办法见 `GapStretcher`）。
///
/// 这个接收端里这样的两步很多：接听台在锁里定了「谁落座、谁被顶掉」，出了锁才去关连接、叫醒等的人；一通电话
/// 验证通过，先在接听台记上、再去摘上一通的事件通道；喊停先让接听台停、再取消任务、再关口……每条连接各有
/// 自己的任务，这些两步之间别的任务都插得进来。
///
/// - 平时什么都不做，发布构建里整个编译掉。
/// - `CASTLINK_INTERLEAVE=种子[:最多停几微秒]`：每走到一处按种子随机停一会儿（和亿连会话那一套是同一个环境
///   变量，两边一起撑开）。`Tools/ci/stretch-gaps.sh` 拿现成的用例一个种子跑一遍。
/// - 用例可以用 `ReceiverInterleaving.install` 在指定的一处停住，把某一种先后做成确定的。
///   **在 actor 里面的那几处（`Gap.insideAnActor`）不能拿来停住**：停在那里是把整个 actor 拖住，用例自己只要
///   再碰这个 actor（发一条命令、要一次关键帧）就一起卡到超时。随机停在这几处也是拖住整个 actor——别人进
///   不来，只能排在门口等下一个真正的挂起点；所以它们撑开的是「紧跟着的那个 await 上谁先进来」。
enum ReceiverInterleaving {
    /// 空当在哪。名字说的是「刚做完什么」。
    enum Gap: String, CaseIterable, Sendable {
        // MARK: 启动与喊停

        /// 占住了「正在启动」，还没开口。
        case startClaimed
        /// 四个口都听上了，还没放行事件通道、没起接听任务。
        case listenersOpened
        /// 四个接听任务起来了，还没在锁里登记（喊停要取的就是登记的这些）。
        case acceptLoopsUp
        /// 占住了「正在喊停」，还没去取登记着的口和任务。
        case stopClaimed
        /// 登记着的口和任务取出来了，还没让接听台停。
        case stopTookOver
        /// 接听台停了（当前通话作废、门厅放行），还没取消任务。
        case stopDeskStopped
        /// 任务都取消了，还没关监听口。
        case stopTasksCancelled
        /// 监听口关了，还没关坐着的连接。
        case stopListenersClosed
        /// 坐着的连接关了，还没停盯关键帧的那一位、没关事件通道。
        case stopSeatedClosed
        /// 事件通道关了，还没等各条连接的任务走完。
        case stopEventsClosed

        // MARK: 接听台

        /// 控制连接验证通过，在锁里顶上去了，还没叫醒被清出门厅的那些。
        case deskCallPromoted
        /// 一路流的参数在锁里落定了（门厅里最新的那条落座），还没叫醒等这一路的那些。
        case deskStreamSeated
        /// 接听台在锁里停了，还没叫醒门厅里的那些。
        case deskStopped
        /// 门厅里等的那条被叫醒（或者被取消）了，还没回锁里取结果。
        case deskWaitWoke
        /// 新连接的任务起来了，还没登记进「每条连接的任务」那张表。
        case handlerSpawned

        // MARK: 控制连接

        /// 控制连接登记了，还没关因此被挤掉的那些没验证的连接。
        case controlAdmitted
        /// 一条请求处理完了（SETUP / TEARDOWN 在接听台里已经落定），还没办它带出来的事、没应答。
        case requestHandled
        /// 这条连接成了当前通话（接听台里已经顶掉上一通），还没摘上一通的事件通道。
        case callPromoted
        /// 上一通的事件通道摘了，还没关上一通名下的连接。
        case previousEventsDropped
        /// 上一通名下的连接关了，还没停它的声音和时钟。
        case previousCallClosed
        /// 这条请求带出来的事办完了（关连接、起停声音通道），还没把应答发出去。
        case requestSettled
        /// 应答发出去了，还没读下一段。
        case replySent
        /// 控制连接读到头了，还没在接听台里结束这一通。
        case controlReadEnded
        /// 接听台里这一通结束了，还没摘它的事件通道。
        case callEndedAtDesk
        /// 这一通的事件通道摘了，还没关它名下的连接。
        case callEventsDropped

        // MARK: 事件连接与事件通道

        /// 事件连接落座了，还没挂到事件通道上。
        case eventSeated
        /// 事件连接挂上了，还没报「事件通道开了」。
        case eventAttached
        /// 事件连接读到头了，还没告诉事件通道。
        case eventReadEnded
        /// 事件通道摘掉了这条连接，还没空出接听台上的位置、没报。
        case eventDetached
        /// 事件通道换上了新连接（开场和补发的都排好了），还没关换下来的那条。
        case eventBoxSwapped
        /// 事件通道在自己这里摘掉了一条连接（被顶掉、通话结束、发不出去、喊停），还没关它。
        case eventBoxDetached
        /// 写任务取到了下一条命令（编好了序号），还没加密、没发。
        case commandDequeued
        /// 一条命令发出去了，还没取下一条。
        case commandSent

        // MARK: 画面与声音连接

        /// 画面连接落座了，还没报「画面开始了」。
        case mediaSeated
        /// 「画面开始了」报了，还没告诉盯关键帧的那一位。
        case videoStartReported
        /// 一个单元解出来、认过了，还没告诉盯关键帧的那一位、没交出去。
        case unitDecoded
        /// 一个单元交出去了（盯关键帧的那一位在这之前已经知道了），还没读下一个。
        case unitHandedOn
        /// 画面连接读到头了，还没告诉盯关键帧的那一位。
        case mediaReadEnded
        /// 盯关键帧的那一位知道画面走了，还没空出接听台上的位置、没报。
        case videoStopNoted
        /// 声音连接落座了，还没开始读。
        case audioSeated
        /// 声音连接读到头了，还没空出接听台上的位置、没告诉麦克风那本账。
        case audioReadEnded
        /// 接听台和麦克风那本账都知道这条声音连接走了，还没关它。
        case audioLeftNoted

        // MARK: 盯关键帧的那一位

        /// 记下「刚要过」了，还没把请求排进事件通道。
        case keyframeAskNoted
        /// 请求排进事件通道了，还没起追的任务。
        ///
        /// 这一处**撑不开**名字说的那个先后：从这里到返回都不挂起，别人插不进来（能插进来的地方是它前面
        /// 「把请求排进事件通道」那个 await，那之后的判断是重新看过状态的）。留着只是让这一段慢一点。
        case keyframeAskQueued
        /// 追的任务到点了，还没去看要不要再要。
        ///
        /// 这一处也**撑不开**名字说的那个先后：追的任务在 actor 上跑，「到点了」和「去看」之间别人能不能插
        /// 进来，是在从等待跳回 actor 的那一下定的，在这一处前面。
        case keyframeRetryDue
        /// 先没发的那一次请求到点了，还没去发。和上一处一样**撑不开**名字说的先后（在 actor 上跑）。
        case keyframePostponedDue
        /// 盯关键帧的那一位喊停了、几个任务取消了，还没等它们走完。
        case chaserStopping

        /// 每个单元、每条命令都要过的那几处。
        static let perItem: Set<Gap> = [.unitDecoded, .unitHandedOn, .commandDequeued, .commandSent]

        /// 在 actor 里面的那几处（事件通道、盯关键帧的那一位）：不能拿来停住，见上面的说明。
        /// 写任务里的两处（`commandDequeued`、`commandSent`）不在里面——写任务不在 actor 上跑。
        static let insideAnActor: Set<Gap> = [
            .eventBoxSwapped, .eventBoxDetached, .keyframeAskNoted, .keyframeAskQueued, .keyframeRetryDue,
            .keyframePostponedDue, .chaserStopping,
        ]
    }

    #if DEBUG
    static let stretcher = GapStretcher<Gap>(gaps: Gap.allCases, perItem: Gap.perItem)

    /// 换一个走到空当时叫的东西（nil 是不要了），返回之前装着的。用例用完要把之前的装回去。
    @discardableResult
    static func install(_ new: GapStretcher<Gap>.Visitor?) -> GapStretcher<Gap>.Visitor? {
        stretcher.install(new)
    }
    #endif

    @inline(__always)
    static func at(_ gap: @autoclosure () -> Gap) {
        #if DEBUG
        stretcher.visit(gap())
        #endif
    }
}
