import Foundation

/// 连接接收端这一步失败了，并且宿知道具体卡在哪里。
///
/// 只在分得清的时候抛它。别的情形仍旧抛 `TransportError`（连不上接收端的端口、连接断了）
/// 或 `ProtocolError`（对端不应答、拒绝、报文不对）。
public enum SinkConnectError: Error, Sendable, Equatable {
    /// 本机要监听的端口开不起来。抛这个的时候还没有向接收端发过任何东西。
    ///
    /// `inUse` 说的是原因：端口已经被占着（端口固定的协议上——亿连是 10922、10711、10710——多半是手机上
    /// 另一个投屏应用，也可能是自己上一轮的监听还没放掉；宿已经短暂重试过）。只有这一种才能提示用户
    /// 「请关闭其他投屏应用」；别的原因（地址不属于本机、没有权限）为假，那样提示就是误导。
    case localPortUnavailable(port: Int, inUse: Bool)
    /// 接收端答应了邀请，却在时限内一条连接都没有连回来。`invitesSent` 是这次握手里发出去的邀请数，
    /// `invitesAccepted` 是其中被答应的。
    ///
    /// 真的亿连接收端认为上一次会话还连着的时候就是这样：邀请来者不拒地答应，但不执行。
    /// 用户在车机上退出再打开投屏应用就能解决。
    case invitedButNoCallback(invitesSent: Int, invitesAccepted: Int)
    /// 接收端自己的软件没有激活，它查完授权就把连接断了（亿连：车机的投屏应用没有授权文件，弹
    /// 「软件尚未激活」）。再连也是同样的结果，而每连一次接收端都弹一次框，所以不该重试；要在接收端
    /// 那头解决。
    ///
    /// 握手还没走完就被断开时由 `connect` 抛出（真接收端实测是这一种）；握手走完之后才被断开时是
    /// 会话的 `SinkSession.terminalFailure`，编排器不重连、把它当成这次投屏结束的原因。
    case receiverNotActivated
}

/// 接收端自己要求这一次投屏停下（亿连：车机发来「请手机停止服务」，`0x106F0`——司机在车机上退出了投屏，
/// 或者车机换了别的连接）。**不是失败**。
///
/// 会话收到这样的要求就到此为止，`SinkSession.terminalFailure` 给出它；握手途中收到的由 `connect` 抛出。
/// 编排器看到它不重连——再去邀请，等于把接收端刚退出的投屏又拉回来——`SessionCoordinator.run` 把它原样抛出，
/// 上层照「接收端那边停的」收场，这一台不自动连回去，直到用户自己再点。
public struct ReceiverAskedToStop: Error, Sendable, Equatable {
    public init() {}
}
