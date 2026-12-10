#if canImport(Network)
import CastLinkPorts
import Foundation
import Network

/// 链路连通性的真实适配器：`ConnectivityMonitor` over `NWPathMonitor`。
/// 给 `RuntimeEnv.connectivity` 用：链路一恢复，`SessionCoordinator` 就重连，不必干等套接字超时。
///
/// 只在连通性**变化**时产出事件（第一次得知状态也算一次变化）；系统对同一状态的重复通知不转发。
/// 刚构造出来、系统还没给出第一次路径时，`current()` 读到的是 `down`（实测如此，即使链路是通的）；
/// 随后一定会有第一条事件给出真实状态，所以调用方应当「先看 `current()`，不通就等事件」。
public final class NWConnectivityMonitor: ConnectivityMonitor, @unchecked Sendable {
    private let monitor: NWPathMonitor
    private let broadcast: ConnectivityBroadcast

    /// 每读一次是一条独立的订阅，已经知道状态的话先给一条当前状态（端口契约，见 `ConnectivityMonitor.events`）。
    public var events: AsyncStream<LinkConnectivity> { broadcast.subscribe() }

    /// - Parameter interface: 只看这一类网卡（例如只关心 Wi‑Fi / 热点）；`nil` 表示任意网卡。
    public init(interface: InterfaceKind? = nil) {
        if let interface {
            monitor = NWPathMonitor(requiredInterfaceType: NWTransportFabric.interfaceType(interface))
        } else {
            monitor = NWPathMonitor()
        }
        let broadcast = ConnectivityBroadcast()
        self.broadcast = broadcast
        // 回调都在下面这条串行队列上，「比一下再发」不会交错。
        monitor.pathUpdateHandler = { path in
            let next = Self.connectivity(of: path)
            if broadcast.current != next { broadcast.send(next) }
        }
        monitor.start(queue: DispatchQueue(label: "castlink.nw.path"))
    }

    public func current() -> LinkConnectivity {
        broadcast.current ?? Self.connectivity(of: monitor.currentPath)
    }

    /// 停止监听并结束所有订阅。
    public func stop() {
        monitor.cancel()
        broadcast.finish()
    }

    deinit {
        monitor.cancel()
        broadcast.finish()
    }

    private static func connectivity(of path: NWPath) -> LinkConnectivity {
        path.status == .satisfied ? .up : .down
    }
}
#endif
