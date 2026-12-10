import CastLinkPorts
import Foundation

/// 本机地址端口的仿真实现：测试用 `set` 脚本化「连上热点」「换了网段」「断网」。
public final class VirtualLocalAddresses: LocalAddressProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var addresses: [LocalAddress]
    private var ipv6: [String]

    public init(_ addresses: [LocalAddress] = [], ipv6: [String] = []) {
        self.addresses = addresses
        self.ipv6 = ipv6
    }

    public func set(_ addresses: [LocalAddress]) {
        lock.withLock { self.addresses = addresses }
    }

    /// 本机的 IPv6 地址换成这些（写法随意，可以带 `%网卡`）。
    public func setIPv6(_ addresses: [String]) {
        lock.withLock { self.ipv6 = addresses }
    }

    public func currentIPv6Addresses() -> [String] {
        lock.withLock { ipv6 }
    }

    public func currentAddresses() -> [LocalAddress] {
        lock.withLock { addresses }.sorted {
            ($0.interfaceName, $0.address) < ($1.interfaceName, $1.address)
        }
    }
}
