import CastLinkCore
import CastLinkPorts
import Foundation

/// 「这一台再出现时不自动连」里说得出确定原因的那两种：车机热点名称不是手机连着的那个、车机的投屏软件没
/// 激活。这两种是确定的——用户不改东西，一直留在前台再试多少次也是同样的结果，前一种每试一次手机还被踢下
/// 车机的网络一次，后一种车机每次弹一遍「尚未激活」；所以按到用户动手为止，界面拿它说明「这一台为什么没有
/// 自动连」。
///
/// 只记在内存里：重新打开 App、从后台回到前台，之前按着的都不作数，照常再连一次（`CastController` 在回到
/// 前台的那一下全放开）。别的「没开始成」不进这里。「密码多半不对」也不进：内容源自己都说不死——名称密码
/// 都对、系统这一次就是没来连的也落在那一种里，一个说不死的判断不拿到界面上说成「为什么没有自动连」。
///
/// 按接收端的键记（`ReceiverInterfaceSize.key(for:)`，和「有没有麦克风」那几份同一个键）。放开归控制器管
/// （`CastController`）：用户自己点了投这一台、给这一台存了新的 Wi‑Fi（只放开「名称对不上」的）、这一台出了
/// 画面、App 从后台回到前台。
public struct AutoConnectHoldOffs: Sendable {
    /// 为什么按住。
    public enum Why: String, Sendable, CaseIterable {
        case wifiNameMismatch
        case receiverNotActivated

        /// 这个失败原因是不是说得出确定原因的那两种之一。
        public init?(_ reason: CastFailure.Reason) {
            switch reason {
            case .wifiNameMismatch: self = .wifiNameMismatch
            case .receiverNotActivated: self = .receiverNotActivated
            default: return nil
            }
        }

        /// 投 `peer` 的这一次以 `reason` 失败了：要不要照这两种按住、记成哪一种。原因是那两种才记；`peer` 是
        /// 蓝牙上听到、还没在网络上找到的那一台**暂定的**接收端（`origin == .bluetooth`）时不记——列表里永远
        /// 不会有它，它的键还和同一种协议里别的没有身份的接收端是同一个，记了只会按错人。
        public init?(_ reason: CastFailure.Reason, failingOn peer: DiscoveredPeer) {
            guard peer.origin != .bluetooth else { return nil }
            self.init(reason)
        }
    }

    private var held: [String: Why] = [:]

    public init() {}

    /// 这一台现在因为什么按着；没按着为 nil。
    public func why(for receiver: String) -> Why? { held[receiver] }

    /// 现在按着的每一台和原因（给快照用）。
    public func all() -> [String: Why] { held }

    /// 按住这一台。扫描到的车机不按（`ReceiverInterfaceSize.isKept(key:)`）：它名下什么都不记，也从不自动连。
    public mutating func hold(_ receiver: String, why: Why) {
        guard ReceiverInterfaceSize.isKept(key: receiver) else { return }
        held[receiver] = why
    }

    /// 放开这一台。本来就没按着什么都不做。返回原来是不是按着。
    @discardableResult
    public mutating func release(_ receiver: String) -> Bool {
        held.removeValue(forKey: receiver) != nil
    }

    /// 全放开（App 从后台回到前台）。
    public mutating func releaseAll() {
        held = [:]
    }
}
