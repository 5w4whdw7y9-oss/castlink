import CastLinkCore
import CastLinkPorts
import Foundation

/// 一次投屏此刻处在什么状态。
public enum SessionPhase: Sendable, Equatable {
    /// 正在连接（首连）。
    case connecting
    /// 已连上，画面格式已定，等第一帧。启动之后画面才来的内容源（车载界面的源要先等手机的系统连过来，
    /// 可能要好几秒，也可能等不来）在交出第一帧之前一直是这个状态。
    case starting(NegotiatedFormat)
    /// 正在出画面。
    case streaming(NegotiatedFormat)
    /// 中断了，正在重连。`attempt` 是连续第几次尝试，`cause` 是最近一次中断或连不上的原因。
    case reconnecting(attempt: Int, cause: CastFailure)
    /// 链路（热点 / Wi‑Fi）断着，等它恢复。
    case waitingForLink
}

/// 把编排器回报的事件攒成界面要的进度（纯状态，无 I/O）。
public struct SessionProgress: Sendable, Equatable {
    /// 正在连（或连着）的接收端；重连时地址变了会跟着更新。
    public private(set) var peer: DiscoveredPeer
    public private(set) var phase: SessionPhase = .connecting
    /// 出过画面之后，又成功接上了多少次。
    public private(set) var reconnects = 0
    /// 是否出过画面。失败归因要看它：出过画面之后断的，是媒体阶段的问题。
    public private(set) var hasStreamed = false
    /// 这一次投屏里内容源交出过画面没有（`pictureArrived()`）。不用等第一帧的内容源，一开始就算有。
    private var pictureSeen: Bool
    /// 编排器已经报了「出画面」（内容源起来了、会话在送），只差第一帧画面。
    private var awaitingPicture = false
    /// 接收端此刻在不在显示投屏的画面（编排器的 `onPresence` 报来的最新一次；没报过就是在显示）。
    public private(set) var presence: SinkPresence = .presenting
    private var lastCause: CastFailure?
    private var isConnected = false

    /// - Parameter waitsForFirstPicture: 内容源的启动调用返回时画面还没有来
    ///   （`SourceCapabilities.firstPictureComesLater`）：「正在出画面」要等它真交出第一帧。
    public init(peer: DiscoveredPeer, waitsForFirstPicture: Bool = false) {
        self.peer = peer
        pictureSeen = !waitsForFirstPicture
    }

    /// 出错时是否已经过了握手与协商。给 `CastFailure.diagnose` 用。
    public var isPastHandshake: Bool { isConnected || hasStreamed }

    public mutating func apply(_ event: SessionEvent) {
        switch event {
        case .connecting(let target, let attempt):
            peer = target
            isConnected = false
            if let lastCause, hasStreamed || attempt > 0 {
                phase = .reconnecting(attempt: max(1, attempt), cause: lastCause)
            } else if hasStreamed {
                // 链路恢复后的重连：没有失败原因可报，沿用「等链路」直到连上。
                phase = .waitingForLink
            } else {
                phase = .connecting
            }
        case .connected(let negotiated):
            isConnected = true
            // 新的一条会话：编排器还没为它报过「出画面」。
            awaitingPicture = false
            // 连上了：上一次失败的原因到此为止。留着的话，这条会话还没出画面链路就掉了，链路回来之后的
            // 「正在重连」带的还是那个早就过去的原因。
            lastCause = nil
            phase = .starting(negotiated)
        case .streaming:
            // 「出画面」只接在「已连上」后面：格式就是那时谈成的（或之后接收端中途改成的）那一个。
            guard case .starting = phase else { return }
            // 编排器的「出画面」是内容源的启动调用返回那一刻报的。启动之后画面才来的内容源（车载界面的
            // 源要等手机的系统连过来），界面上的「正在投屏」要等它真交出过一帧；重连之后接着送的不用
            // 再等（这一次投屏已经出过画面）。
            if pictureSeen { enterStreaming() } else { awaitingPicture = true }
        case .interrupted(let error):
            let cause = CastFailure.diagnose(error, afterConnected: isPastHandshake)
            lastCause = cause
            isConnected = false
            let attempt: Int
            if case .reconnecting(let previous, _) = phase { attempt = previous + 1 } else { attempt = 1 }
            phase = .reconnecting(attempt: attempt, cause: cause)
        case .waitingForLink:
            isConnected = false
            phase = .waitingForLink
        }
        // 会话没了、或者新建了一条：都从「在显示」重新算起。只有「出画面」是同一条会话往下走。
        if case .streaming = event { return }
        presence = .presenting
    }

    /// 没人宣告、试连到的那一台在握手里报了自己的身份：从此它是有身份的那一台（照宣告出来的算），地址不变。
    /// 已经有身份的、蓝牙里暂定的那一台不动。
    public mutating func identified(as identity: String, name: String? = nil) {
        guard peer.identity == nil, peer.origin == .probed else { return }
        peer = DiscoveredPeer(
            id: peer.id, name: name ?? peer.name, sinkID: peer.sinkID, identity: identity, origin: .announced)
    }

    /// 内容源交出了这一次投屏的第一帧画面（控制器的计量口看到的）。正连着的这条会话编排器已经报过
    /// 「出画面」的话，这一刻才算正在出画面；还没报、或者会话正断着，就先记下，等它（下一条会话）报。
    public mutating func pictureArrived() {
        guard !pictureSeen else { return }
        pictureSeen = true
        if awaitingPicture { enterStreaming() }
    }

    /// 只有正连着、等第一帧的会话才进得来（断着的时候到的画面不算数）。
    private mutating func enterStreaming() {
        guard case .starting(let format) = phase else { return }
        awaitingPicture = false
        if hasStreamed { reconnects += 1 }
        hasStreamed = true
        lastCause = nil
        phase = .streaming(format)
    }

    /// 接收端在一条会话的中途改了它要的格式，投屏照常继续（编排器的 `onFormatChange`）。
    /// 正连着的（等第一帧、出着画面）当场换成新格式；正在重连、等链路的不动——那条会话已经没了，
    /// 下一次连上时带的才是它的格式（迟到的通知不该把旧会话的格式写回来）。
    public mutating func formatChanged(_ changed: NegotiatedFormat) {
        switch phase {
        case .starting: phase = .starting(changed)
        case .streaming: phase = .streaming(changed)
        case .connecting, .reconnecting, .waitingForLink: break
        }
    }

    /// 接收端切到别的界面去了、正在自己恢复画面、回到投屏页面了（编排器的 `onPresence`）。
    /// 只对正连着的会话有意义：没连上、正在重连、等链路的时候不记——那条会话已经没了，这时恒为
    /// 「在显示」（见 `apply`），下一条也总是从「在显示」开始。
    public mutating func presenceChanged(_ changed: SinkPresence) {
        switch phase {
        case .starting, .streaming: presence = changed
        case .connecting, .reconnecting, .waitingForLink: break
        }
    }
}
