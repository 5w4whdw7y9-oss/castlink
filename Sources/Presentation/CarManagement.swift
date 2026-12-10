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
    public func carManagement(about receiver: ReceiverRow?, in snapshot: CastSnapshot) -> CarManagementRow? {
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
        let activeForThisCar =
            snapshot.session.map {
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
}
