import CastLinkCore
import Foundation

/// 上一次投屏是怎么结束的。
public struct SessionEnding: Sendable, Equatable {
    public enum Cause: Sendable, Equatable {
        /// 用户在 App 里点了停止。
        case stoppedInApp
        /// 内容源自己结束了。
        case sourceFinished
        /// 投着的时候和接收端的连接断了，没有再连回来，这一次到此为止。不是失败。两种收法：一直在等（网络
        /// 没了），等了 `CastController.receiverReturnLimit` 控制器自己收（用户下车没点停止：不能一直占着
        /// 后台、一直请手机回来）；网络还在、连着重连到额度用完也连不上，而这一次投屏
        /// 出过画面（用户下车回家、手机连上了家里的 Wi‑Fi）。没出过画面就连不上的是失败。
        case receiverDidNotReturn
        /// 接收端自己要求停的（亿连：司机在车机上退出了投屏、车机换了别的连接，车机发来「请手机停止服务」；
        /// 编排器抛出 `ReceiverAskedToStop`）。不是失败、不出失败卡。算人工断开：之后十分钟之内不自动连回去，
        /// 用户自己再点开始就放开（`CastController` 里人工断开的那一格）。
        case receiverAskedToStop
        /// 失败。
        case failed(CastFailure)
    }

    /// 投到哪台接收端。手填地址的也带（`id` 是「地址:端口」）。
    public var peer: DiscoveredPeer
    /// 用的哪个内容源。
    public var source: SourceID
    public var cause: Cause
    /// 这一次带去请手机连的热点，是车机刚在蓝牙里给的（不是库里存着的）。界面拿它分「连上了车机热点、在上面
    /// 找不到车机」的两种说法：车机刚在蓝牙里答过，它的投屏应用是开着的，叫人「打开」是空话，该叫他退出重开；
    /// 带着存着的热点去连的那一种，应用可能根本没开。
    public var hotspotCameOverBluetooth: Bool
    /// 收场的这一次之前，这一轮里 App 已经自己再试过几次（`CastController.autoRetryDelays`）。没再试过为 0；
    /// 试完了还不成的那一次等于一轮的上限。界面拿它说「已自动重试 N 次」。
    public var automaticRetries: Int

    public init(
        peer: DiscoveredPeer, source: SourceID, cause: Cause, hotspotCameOverBluetooth: Bool = false,
        automaticRetries: Int = 0
    ) {
        self.peer = peer
        self.source = source
        self.cause = cause
        self.hotspotCameOverBluetooth = hotspotCameOverBluetooth
        self.automaticRetries = automaticRetries
    }

    /// 是失败的话，失败的归因。
    public var failure: CastFailure? {
        if case .failed(let failure) = cause { return failure }
        return nil
    }
}
