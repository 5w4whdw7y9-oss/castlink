import CastLinkCore
import CastLinkPorts
import Foundation

/// 设备列表里的一行。
public struct ReceiverRow: Sendable, Equatable, Identifiable {
    public let peer: DiscoveredPeer
    /// 是不是上次用过的那一台。
    public let isLastUsed: Bool

    /// 平常是 `ReceiverList` 造的；界面给「上次用的那一台不在列表里」那一组现造一行时也用（`CastPresentation.carsAtHome`）。
    public init(peer: DiscoveredPeer, isLastUsed: Bool) {
        self.peer = peer
        self.isLastUsed = isLastUsed
    }

    public var id: String { ReceiverList.rowID(sink: peer.sinkID, peerID: peer.id) }
}

/// 某种协议的发现为什么不工作。
public enum DiscoveryIssue: Sendable, Equatable {
    /// 没有本地网络权限：要引导用户去系统设置里打开。
    case localNetworkPermissionDenied
    /// 其余原因；文本只供诊断。
    case unavailable(String)
}

/// 首页的设备列表（纯状态，无 I/O）：把发现事件汇成一张表。控制器只找选定的那一种投屏协议，
/// 所以表里任何时候都只有那一种的接收端。
///
/// 排序：上次用过的排最前，其余按名字，名字相同按行标识——顺序稳定，列表不会无故跳动。
public struct ReceiverList: Sendable, Equatable {
    public private(set) var rows: [ReceiverRow] = []
    /// 哪些协议的发现出了问题。
    public private(set) var issues: [SinkID: DiscoveryIssue] = [:]
    private var peers: [String: DiscoveredPeer] = [:]
    private var lastUsed: RememberedReceiver?

    public init(lastUsed: RememberedReceiver? = nil) {
        self.lastUsed = lastUsed
    }

    static func rowID(sink: SinkID, peerID: String) -> String { "\(sink.raw)|\(peerID)" }

    /// 一种协议报来的发现事件。
    public mutating func apply(_ event: PeerEvent, from sink: SinkID) {
        switch event {
        case .appeared(let peer), .updated(let peer):
            peers[Self.rowID(sink: sink, peerID: peer.id)] = peer
        case .disappeared(let peerID):
            peers[Self.rowID(sink: sink, peerID: peerID)] = nil
        }
        rebuild()
    }

    /// 一种协议的发现结束了。带错误结束的记为问题；它之前报过的接收端留在表里
    /// （对端固定的协议报完就结束，接收端仍然有效）。
    public mutating func discoveryEnded(for sink: SinkID, error: (any Error)?) {
        guard let error else { return }
        if let known = error as? ServiceDiscoveryError, known == .permissionDenied {
            issues[sink] = .localNetworkPermissionDenied
        } else {
            issues[sink] = .unavailable(ErrorDigest.of(error))
        }
    }

    /// 一种协议的发现重新开始：清掉它的问题和它之前报的接收端，等它重新报。
    public mutating func discoveryRestarted(for sink: SinkID) {
        issues[sink] = nil
        let prefix = Self.rowID(sink: sink, peerID: "")
        peers = peers.filter { !$0.key.hasPrefix(prefix) }
        rebuild()
    }

    /// 只留这一种协议的接收端和问题（换了投屏协议：列表里只该有选定的那一种）。
    public mutating func keepOnly(_ sink: SinkID?) {
        issues = issues.filter { $0.key == sink }
        peers = peers.filter { $0.value.sinkID == sink }
        rebuild()
    }

    public mutating func setLastUsed(_ receiver: RememberedReceiver?) {
        lastUsed = receiver
        rebuild()
    }

    /// 记住的那台接收端现在是否在表里。
    public func row(matching receiver: RememberedReceiver) -> ReceiverRow? {
        rows.first { receiver.matches($0.peer) }
    }

    /// 同一台接收端现在的样子：先按身份找（地址可能已经变了），找不到再按原来的行找。都没有返回 nil。
    public func current(of peer: DiscoveredPeer) -> DiscoveredPeer? {
        if let identity = peer.identity,
            let moved = rows.first(where: { $0.peer.sinkID == peer.sinkID && $0.peer.identity == identity })
        {
            return moved.peer
        }
        return peers[Self.rowID(sink: peer.sinkID, peerID: peer.id)]
    }

    private mutating func rebuild() {
        rows = peers.values
            .map { ReceiverRow(peer: $0, isLastUsed: lastUsed?.matches($0) ?? false) }
            .sorted { lhs, rhs in
                if lhs.isLastUsed != rhs.isLastUsed { return lhs.isLastUsed }
                if lhs.peer.name != rhs.peer.name { return lhs.peer.name < rhs.peer.name }
                return lhs.id < rhs.id
            }
    }
}
