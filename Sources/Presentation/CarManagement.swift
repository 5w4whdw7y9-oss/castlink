import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import Foundation

/// 车机详情页里的「自动连接」开关与底部「删除此车机」展示数据。
/// 只对「用过的车机」（匹配 `snapshot.lastReceiver` 的非浏览器车机）出现；仅搜到、未投过的车机页不显示。
public struct CarManagementRow: Sendable, Equatable {
    public let receiverKey: String
    public let carName: String
    public let autoConnect: Bool
    public let autoConnectTitle: String
    public let autoConnectFooter: String
    public let deleteTitle: String
    public let deleteConfirmTitle: String
    public let deleteMessage: String
    public let canDelete: Bool
    public let deleteDisabledNote: String?

    public init(
        receiverKey: String, carName: String, autoConnect: Bool,
        autoConnectTitle: String, autoConnectFooter: String,
        deleteTitle: String, deleteConfirmTitle: String, deleteMessage: String,
        canDelete: Bool, deleteDisabledNote: String?
    ) {
        self.receiverKey = receiverKey
        self.carName = carName
        self.autoConnect = autoConnect
        self.autoConnectTitle = autoConnectTitle
        self.autoConnectFooter = autoConnectFooter
        self.deleteTitle = deleteTitle
        self.deleteConfirmTitle = deleteConfirmTitle
        self.deleteMessage = deleteMessage
        self.canDelete = canDelete
        self.deleteDisabledNote = deleteDisabledNote
    }
}

extension CastPresentation {
    /// 车机详情页里的「自动连接」与「删除此车机」。
    /// 仅匹配当前记住的「用过的车机」（非浏览器、非扫描找到的无身份车机）时返回；其余返回 nil。
    ///
    /// 界面手里的这一行认不出、控制器却认得出是哪一台用过的车机时（试连找到、握手里报了编号的那一台；带着热点
    /// 去连、还在暂定那一台上的那一次），照控制器认出的那一台给（`carBehind(_:in:)`）：投着它的时候这两样照样
    /// 摆着，「删除此车机」灰着、带那一句。
    ///
    /// 这一页手里没有哪一行、而正有一次投屏时（车机连上之后撤了宣告，清单里没有它那一行了），说的就是投着的
    /// 那一台：照它给（`carBeingCast(in:)`）。
    public func carManagement(about receiver: ReceiverRow?, in snapshot: CastSnapshot) -> CarManagementRow? {
        let receiver = carBehind(receiver, in: snapshot) ?? receiver ?? carBeingCast(in: snapshot)
        guard let peer = receiver?.peer,
            ReceiverStyle.of(peer.sinkID).group != .web,
            ReceiverInterfaceSize.isKept(peer)
        else { return nil }
        let key = ReceiverInterfaceSize.key(for: peer)
        // 用过的每一台都有这两样：上次用的那一台，和清单里别的记着的车机。
        let isLast = snapshot.lastReceiver?.matches(peer) ?? false
        guard isLast || snapshot.cars.contains(where: { $0.remembered && $0.settingsKey == key }) else {
            return nil
        }
        // 这一次投屏还在暂定的那一台上时（还没在网络上找到车机），它算在谁名下清单里写着：那一台正挂着这一次。
        let castingForThisCar = snapshot.cars.contains { car in
            guard car.settingsKey == key, snapshot.session != nil else { return false }
            switch car.activity {
            case .joiningHotspot, .locating, .session: return true
            case .none, .bluetooth, .retrying, .awaited, .ended: return false
            }
        }
        let activeForThisCar =
            castingForThisCar
            || snapshot.session.map {
                CarDataRegistry.peer($0.peer, belongsTo: key, lastReceiver: snapshot.lastReceiver)
            } ?? false
        let name = displayName(of: peer)
        return CarManagementRow(
            receiverKey: key,
            carName: name,
            autoConnect: snapshot.autoConnects(for: key),
            autoConnectTitle: copy.carAutoConnect,
            autoConnectFooter: copy.carAutoConnectFooter,
            deleteTitle: copy.deleteCar,
            deleteConfirmTitle: copy.deleteCarConfirm,
            deleteMessage: copy.deleteCarMessage(name),
            canDelete: !activeForThisCar,
            deleteDisabledNote: activeForThisCar ? copy.deleteCarWhileCasting : nil)
    }

    /// 正在投的那一台，拼成详情页认的一行：它带着身份、名下记得东西才给；暂定的、扫描到的那几种没有身份，为 nil。
    func carBeingCast(in snapshot: CastSnapshot) -> ReceiverRow? {
        guard let peer = snapshot.session?.peer, peer.identity != nil, Self.keepsSettings(of: peer) else {
            return nil
        }
        return ReceiverRow(peer: peer, isLastUsed: snapshot.lastReceiver?.matches(peer) ?? false)
    }
}
