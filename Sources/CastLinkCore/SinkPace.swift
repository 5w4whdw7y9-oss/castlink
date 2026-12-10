import Foundation

/// 接收端跟不跟得上内容源现在出画面的速度。
public enum SinkPace: Sendable, Equatable {
    /// 跟得上。说不清这回事的宿也算这一种。
    case keepingUp
    /// 跟不上：画面排着送不出去，隔不了多久就得把排着的整队清掉、让内容源重新出一幅完整的画面接上。画面
    /// 在动的时候会一直这样——内容源是手机时，它每被要一次都要把编码从头来一遍，画面老是刚开始编的样子。
    /// 让内容源少出画面（把帧率上限降下来）就不清了。
    ///
    /// - Parameters:
    ///   - why: 慢在哪一头——**只是线索，界面不要照着它说话**（见 `Cause`）。
    ///   - takenPerSecond: 落后的那一段里接收端每秒实际取走几幅。
    case fallingBehind(why: Cause, takenPerSecond: Int)

    /// 慢在哪一头。宿这头只看得到「送出去的每一幅多大、接收端隔多久来要下一幅」，两种慢法从这头看很像，判断
    /// 会错：头一版拿「往线上写花了多久」来分，真 TCP 上链路限到 500 kbps 也判成了 `receiver`（系统的发送缓冲
    /// 把写都吸走了）。现在的判法只在测试台上对过几遍，真手机、实车上没验过——界面只说「画面跟不上」，不说
    /// 是谁的原因。
    public enum Cause: Sendable, Equatable {
        /// 没看出是链路带不走：接收端取得慢（解码慢），或者比不出来。往返延迟很大时也在这里——每幅隔多久
        /// 取决于往返一趟要多久，这头分不出来。
        case receiver
        /// 链路带不走：大小不同的画面都贴着同一个速率过（那个速率就是链路的带宽）。
        case link
    }
}

extension SinkSession {
    /// 说不清这回事的宿：一个值都不出，流直接结束。
    public var paceChanges: AsyncStream<SinkPace> {
        AsyncStream { $0.finish() }
    }
    public var videoPressureChanges: AsyncStream<Bool> {
        AsyncStream { $0.finish() }
    }
}
