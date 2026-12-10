import CastLinkPorts
import Foundation

/// 脚本化连通性监听：测试里用 `set(_:)` 手动制造热点/链路通断，确定性驱动重连逻辑。
/// 真实对应物是 NWPathMonitor（Apple 适配层，canImport 门控）。
public final class VirtualConnectivityMonitor: ConnectivityMonitor, Sendable {
    private let initial: LinkConnectivity
    private let broadcast: ConnectivityBroadcast

    public init(initial: LinkConnectivity = .up) {
        self.initial = initial
        broadcast = ConnectivityBroadcast(initial: initial)
    }

    public var events: AsyncStream<LinkConnectivity> { broadcast.subscribe() }

    public func current() -> LinkConnectivity { broadcast.current ?? initial }

    /// 推送一次通断变化（相同状态也会如实上报，便于测试去抖逻辑）。
    public func set(_ next: LinkConnectivity) { broadcast.send(next) }

    public func finish() { broadcast.finish() }

    /// 此刻有几个人在订阅。测试据此确认订阅已经就位、收尾之后没有残留。
    public var subscriberCount: Int { broadcast.subscriberCount }
}
