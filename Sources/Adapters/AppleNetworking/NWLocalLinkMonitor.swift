#if canImport(Network)
import CastLinkPorts
import Foundation
import Network

/// App 里给 `RuntimeEnv.connectivity` 用的连通性监听：通不通由 `LocalLinkMonitor` 按「本机有没有连着本地网络」
/// 判（规矩见那里），这里只管在系统说「路径变了」的时候叫它立刻重看一次。
///
/// 系统的路径状态本身不拿来判通断（`NWConnectivityMonitor` 是那样判的，蜂窝在线时看不见 Wi‑Fi 掉线），
/// 但每次变化记一笔 `link.path status=… uses=…`：读记录时能对照「系统觉得通不通」和「我们判的通不通」。
public final class NWLocalLinkMonitor: ConnectivityMonitor, @unchecked Sendable {
    private let link: LocalLinkMonitor
    private let monitor = NWPathMonitor()

    public var events: AsyncStream<LinkConnectivity> { link.events }

    public init(
        addresses: any LocalAddressProvider, clock: any TimeSource,
        policy: LocalLinkMonitor.Policy = LocalLinkMonitor.Policy(), notes: (any DiagnosticNotes)? = nil
    ) {
        let link = LocalLinkMonitor(addresses: addresses, clock: clock, policy: policy, notes: notes)
        self.link = link
        // 回调都在下面这条串行队列上，「和上一笔比一下再记」不会交错。
        let lastNoted = LastNoted()
        monitor.pathUpdateHandler = { path in
            let described = Self.describe(path)
            if described != lastNoted.value {
                lastNoted.value = described
                notes?.note("link.path", ["status": Self.status(path), "uses": Self.interfaces(path)])
            }
            link.recheck()
        }
        monitor.start(queue: DispatchQueue(label: "castlink.nw.local-link"))
    }

    public func current() -> LinkConnectivity { link.current() }

    public func castUses(_ endpoint: TransportEndpoint?) { link.castUses(endpoint) }

    public func castAwaitsNewNetwork() { link.castAwaitsNewNetwork() }

    public func castFoundItsReceiverOnThePresentNetwork(_ endpoint: TransportEndpoint) -> Bool {
        link.castFoundItsReceiverOnThePresentNetwork(endpoint)
    }

    public func castNetworkIsInPlace() -> Bool { link.castNetworkIsInPlace() }

    public func isPresentNow() -> Bool? { link.isPresentNow() }

    public var reportsDownWithin: TimeSpan? { link.reportsDownWithin }

    /// 停止监听并结束所有订阅。
    public func stop() {
        monitor.cancel()
        link.stop()
    }

    deinit {
        monitor.cancel()
        link.stop()
    }

    /// 只在路径回调的那条串行队列上读写。
    private final class LastNoted: @unchecked Sendable {
        var value: String?
    }

    private static func describe(_ path: NWPath) -> String { "\(status(path)) \(interfaces(path))" }

    private static func status(_ path: NWPath) -> String {
        switch path.status {
        case .satisfied: return "satisfied"
        case .unsatisfied: return "unsatisfied"
        case .requiresConnection: return "requiresConnection"
        @unknown default: return "unknown"
        }
    }

    /// 这条路径用到的网卡种类，如 `wifi,cellular`；一种都没有写 `none`。
    private static func interfaces(_ path: NWPath) -> String {
        let kinds: [(NWInterface.InterfaceType, String)] = [
            (.wifi, "wifi"), (.cellular, "cellular"), (.wiredEthernet, "wired"), (.loopback, "loopback"),
            (.other, "other"),
        ]
        let used = kinds.filter { path.usesInterfaceType($0.0) }.map(\.1)
        return used.isEmpty ? "none" : used.joined(separator: ",")
    }
}
#endif
