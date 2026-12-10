import Foundation

/// 接收端此刻在不在显示投屏的画面。
public enum SinkPresence: Sendable, Equatable {
    /// 在显示。说不清这回事的宿也算这一种。
    case presenting
    /// 接收端切到别的界面去了（亿连：司机在车机上切到了收音机、原厂导航，投屏应用退到后台）。
    /// 连接还在，声音照常送，画面它不取；它回来时自己接着取画面，不用重新连接。
    /// 这不是故障：这期间不重连、不算失败，也不该做任何会把接收端拉回投屏页面的事。
    case away
    /// 画面那一路断了，接收端正在自己把它恢复（亿连：车机把画面的两条连接关了又在重新连——来电时把
    /// 投屏挪到另一块屏、从后台回到前台都会这样），已经等了一小会儿还没好。连接还在，声音照常送。
    /// 这是个过渡状态，宿自己管着时限：要么很快回到 `presenting` / `away`，要么会话判失败、走重连。
    /// 和 `away` 一样，这期间不重连、不算失败。界面上是「正在恢复画面」一类的提示。
    case recovering
}

extension SinkSession {
    /// 没有「接收端切到别的界面」这回事的宿：一个值都不出，流直接结束。
    public var presenceChanges: AsyncStream<SinkPresence> {
        AsyncStream { $0.finish() }
    }
}
