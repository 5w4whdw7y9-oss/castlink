import Foundation

/// DNS-SD 服务类型，如 `_EasyConn._tcp`。
///
/// DNS 名不分大小写，所以相等与哈希也不分；域名末尾的点可有可无。
public struct ServiceType: Sendable, Hashable, CustomStringConvertible {
    public let name: String
    public let domain: String
    private let key: String

    public init(_ name: String, domain: String = "local.") {
        self.name = name
        self.domain = domain
        var canonicalDomain = domain.lowercased()
        if canonicalDomain.hasSuffix(".") { canonicalDomain.removeLast() }
        self.key = name.lowercased() + "." + canonicalDomain
    }

    public static func == (lhs: ServiceType, rhs: ServiceType) -> Bool { lhs.key == rhs.key }
    public func hash(into hasher: inout Hasher) { hasher.combine(key) }
    public var description: String { "\(name).\(domain)" }
}

/// 服务实例的稳定身份：实例名 + 类型。不含地址——地址会变，身份不变。
public struct ServiceInstanceID: Sendable, Hashable, CustomStringConvertible {
    public let name: String
    public let type: ServiceType

    public init(name: String, type: ServiceType) {
        self.name = name
        self.type = type
    }

    public var description: String { "\(name).\(type)" }
}

/// 一个**已解析**的服务实例：地址、端口、TXT 都已到手，拿来就能连。
public struct ServiceInstance: Sendable, Equatable {
    public let id: ServiceInstanceID
    /// IP 字面量，IPv4 在前，无重复。IPv6 链路本地地址带 `%接口名`。
    /// 不是实例名，也不是 `.local` 主机名。
    public let addresses: [String]
    /// SRV 记录里的端口。
    public let port: UInt16
    /// TXT 键值。键已小写。
    public let txt: [String: String]

    /// 构造时统一整理：地址去重且 IPv4 排前；TXT 键转小写（大小写不同的同名键，取原键字典序最小的那个）。
    /// 所有适配器都经这里出实例，于是这两条不必各写一遍。
    public init(id: ServiceInstanceID, addresses: [String], port: UInt16, txt: [String: String] = [:]) {
        self.id = id
        var seen = Set<String>()
        let unique = addresses.filter { seen.insert($0).inserted }
        self.addresses = unique.filter(Self.isIPv4Literal) + unique.filter { !Self.isIPv4Literal($0) }
        self.port = port
        var lowered: [String: String] = [:]
        for key in txt.keys.sorted() where lowered[key.lowercased()] == nil {
            lowered[key.lowercased()] = txt[key]
        }
        self.txt = lowered
    }

    /// 是否点分十进制的 IPv4 字面量。
    public static func isIPv4Literal(_ text: String) -> Bool {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        return parts.allSatisfy { part in
            !part.isEmpty && part.count <= 3 && part.allSatisfy { $0.isASCII && $0.isNumber }
                && (Int(part) ?? 256) <= 255
        }
    }
}

/// 浏览期间的变化。
public enum ServiceEvent: Sendable, Equatable {
    /// 实例上线（或订阅时已在线）。
    case appeared(ServiceInstance)
    /// 已上报过的实例，地址、端口或 TXT 变了；带完整新值。
    case updated(ServiceInstance)
    /// 实例下线。
    case disappeared(ServiceInstanceID)
}

public enum ServiceDiscoveryError: Error, Sendable, Equatable {
    /// 没有本地网络权限（iOS 上用户拒绝，或 Info.plist 没声明该服务类型）。
    case permissionDenied
    /// 其余原因；文本只供诊断。
    case unavailable(String)
}

/// 服务发现端口：浏览某一类型的服务。真实 = Bonjour；仿真 = 内存里的服务目录。
///
/// 契约（`ServiceDiscoveryContract` 逐条验证）：
/// - 订阅时已在线的实例各报一次 `appeared`；之后上线的照报。
/// - 只报已解析出地址的实例；解析与重试是适配器的事。
/// - 地址、端口、TXT 任一变化报 `updated`；没有变化不发事件。
/// - 下线报 `disappeared`；同名实例再上线重新报 `appeared`。
/// - 类型匹配不分大小写；只报所浏览的类型。
/// - 多条浏览流互相独立；消费方取消即停止浏览并释放资源。
/// - 没有权限时流以 `ServiceDiscoveryError.permissionDenied` 结束。这是终态：
///   上层在合适的时机（如回到前台）重新 `browse`。
public protocol ServiceBrowser: Sendable {
    func browse(_ type: ServiceType) -> AsyncThrowingStream<ServiceEvent, any Error>
}

/// 要广播的一个服务。
public struct ServiceAdvertisement: Sendable, Equatable {
    public var name: String
    public var type: ServiceType
    public var port: UInt16
    public var txt: [String: String]

    public init(name: String, type: ServiceType, port: UInt16, txt: [String: String] = [:]) {
        self.name = name
        self.type = type
        self.port = port
        self.txt = txt
    }
}

/// 一次进行中的广播。
public protocol ServiceRegistration: Sendable {
    /// 换一份 TXT；浏览方会收到 `updated`。撤回之后调用抛错。
    func update(txt: [String: String]) async throws
    /// 撤回广播；返回时已撤回，浏览方会收到 `disappeared`。可重复调用。
    func cancel() async
}

/// 服务广播端口。真实 = Bonjour；仿真 = 内存里的服务目录。
///
/// 契约：`advertise` 返回后浏览方能看到该实例，名字、端口、TXT 与所给一致。
public protocol ServiceAdvertiser: Sendable {
    func advertise(_ service: ServiceAdvertisement) async throws -> any ServiceRegistration
}
