import Foundation

/// 一条会话此刻还没发出去的有多少。接收端哪一种说得准就给哪一种。
public enum SinkBacklog: Sendable, Equatable {
    /// 排在最前面的那一幅已经等了多久。
    case milliseconds(Int)
    /// 排着没写出去的字节数。
    case bytes(Int)
}

/// 给人看的实时状态里，接收端这一头的数：送出去多少幅画面、自己丢了多少、
/// 整队清过几次、此刻积着多少。
///
/// 只给人看：编排器、控制器不拿它做任何判断（要不要让内容源少出画面看的是 `SinkPace`）。这里没有「丢包」
/// ——连接是 TCP，网络上丢了系统自己重发，接收端这一头看不见；`videoFramesDropped` 是**我们自己**决定不送的
/// （排着的整队清掉、跳到下一个关键帧、观众跟不上被丢）。
public struct SinkLiveStats: Sendable, Equatable {
    /// 这条会话到现在送出去的画面幅数。
    public var videoFramesSent: Int
    /// 这条会话到现在我们自己丢掉、没有送的画面幅数。
    public var videoFramesDropped: Int
    /// 这条会话到现在把排着的整队清掉过几次。
    public var queueClears: Int
    /// 此刻还没发出去的；说不准为 nil（不要拿 0 充）。
    public var backlog: SinkBacklog?
    /// 积到这么多，这一头就把排着的清掉（和 `backlog` 同一种单位）：亿连是队头那一幅等满的时限，车机浏览器是没发
    /// 出去的字节到的那条线。没有这样一条线的接收端为 nil。只给人看——界面拿它说「积压偏高」，这样那句话的根据是
    /// 接收端自己的门槛，不是界面里另编的一个数。
    public var backlogClearsAt: SinkBacklog?
    /// 此刻有几位在看（车机浏览器的接收页）；没有这回事的接收端为 nil。
    public var viewers: Int?

    public init(
        videoFramesSent: Int = 0, videoFramesDropped: Int = 0, queueClears: Int = 0,
        backlog: SinkBacklog? = nil, backlogClearsAt: SinkBacklog? = nil,
        viewers: Int? = nil
    ) {
        self.videoFramesSent = videoFramesSent
        self.videoFramesDropped = videoFramesDropped
        self.queueClears = queueClears
        self.backlog = backlog
        self.backlogClearsAt = backlogClearsAt
        self.viewers = viewers
    }

    /// 把前面几条会话的累计和这一条的合起来：三个累计数相加；积压和观众数是「此刻」的，只认这一条的。
    func adding(current: SinkLiveStats) -> SinkLiveStats {
        SinkLiveStats(
            videoFramesSent: videoFramesSent + current.videoFramesSent,
            videoFramesDropped: videoFramesDropped + current.videoFramesDropped,
            queueClears: queueClears + current.queueClears, backlog: current.backlog,
            backlogClearsAt: current.backlogClearsAt, viewers: current.viewers
        )
    }

    /// 这条会话结束了，留下它的累计：积压和观众数随它没了。
    var settled: SinkLiveStats {
        SinkLiveStats(
            videoFramesSent: videoFramesSent, videoFramesDropped: videoFramesDropped, queueClears: queueClears
        )
    }
}

/// 接收端那头的麦克风此刻有没有在往内容源送（车载界面里用语音助手、打电话时才会开）。
public enum MicrophoneUplink: Sendable, Equatable {
    case off
    case on(sampleRate: Int)
    /// 没在送，而且这台接收端明说它没有麦克风（亿连车机握手里报的 `supportMic` 是假，
    /// `SinkSession.receiverHasMicrophone == false`）：内容源要也不请它录。界面据此说一句「车机报没有麦克风」，
    /// 不写成「麦克风关闭」——那像是随时能开。
    case receiverHasNone
}

/// 转麦克风的那个任务把「开着没有」写在这里，编排器被问到时从这里读。任务不在编排器里跑，所以用锁。
final class MicrophoneUplinkBoard: @unchecked Sendable {
    private let lock = NSLock()
    private var state = MicrophoneUplink.off

    var current: MicrophoneUplink { lock.withLock { state } }
    func set(_ next: MicrophoneUplink) { lock.withLock { state = next } }
}
