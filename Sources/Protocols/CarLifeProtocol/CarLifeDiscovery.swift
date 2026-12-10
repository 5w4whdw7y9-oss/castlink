import CastLinkPorts
import Foundation

/// CarLife 的局域网发现（纯逻辑，不碰网络）。
///
/// 手机与车机靠两种 UDP 报文互相找到对方，之后车机用 TCP 反连手机的七个通道端口：
/// - **信标**：手机每 2 秒向车机的 UDP 7999 发一个字节 `0x01`，在听的车机收到就反连；
/// - **查询**：有的车机改为向手机的 UDP 8999 发一段带 `carlifehost` 的文本来问，
///   手机原路回一段「我准备好了」的 JSON，车机收到就反连。
///
/// 广播在 iOS 上需要组播权限，开发版可能没有，所以除了广播还向本网段的每个地址逐个单播
///（/24 网段最多 254 个一字节的报）。
public enum CarLifeDiscovery {
    public static let beaconPort: UInt16 = 7999
    public static let queryPort: UInt16 = 8999
    public static let beaconPayload = Data([1])
    public static let readyPayload = Data(#"{"carlifehost":"carlife","status":"ready"}"#.utf8)
    /// 信标间隔。
    public static let beaconIntervalNanos: Int64 = 2_000_000_000
    /// 查询报文只看前这么多字节。
    public static let maxQueryBytes = 2048

    /// 一次发现最多发多少轮信标（15 轮 = 30 秒）。发起连接的一方正常情况下早就叫停了（协商完成，
    /// 或 15 秒握手超时，即 8 轮），这是兜底：谁忘了叫停，信标也不会一直发下去。
    public static let maxBeaconRounds = 15
    /// 一个网段里要逐个发的地址不超过这么多时每轮都发，超过时隔一轮发一次。
    public static let denseSweepLimit = 32

    /// 信标该发往哪些地址（首轮，也就是最全的一轮）。
    ///
    /// 指定了车机地址就只发给它；否则发全局广播，再加上每个本地网段的广播地址与网段里的每个地址
    ///（本机自己的地址除外）。结果不重复，顺序稳定：广播在前，逐个地址在后。
    public static func beaconTargets(explicitHost: String?, localAddresses: [LocalAddress]) -> [String] {
        beaconTargets(explicitHost: explicitHost, localAddresses: localAddresses, round: 0)
    }

    /// 第 `round` 轮（从 0 起，每 2 秒一轮）信标该发往哪些地址。
    ///
    /// 广播每轮都发，一个网段只是一个报。逐个地址这一部分按网段大小分两种节奏：
    /// - 小网段（别的地址不超过 `denseSweepLimit` 个；iPhone 个人热点是 /28，13 个）每轮都发。
    ///   量很小，而车机连手机热点正是最常见的接法，晚开机的车机 2 秒内就能被找到。
    /// - 大网段（家里或办公室 Wi‑Fi 的 /24 是 253 个）隔一轮发一次，也就是每 4 秒一遍。首轮照发，
    ///   已经在等的车机立刻被找到；晚到的车机在没有广播权限时最多多等 2 秒；流量减半，
    ///   也不至于每 2 秒把整个网段扫一遍。
    ///
    /// 一次连接（默认 15 秒握手超时，8 轮）在 /24 上总共是 4 遍逐个地址加 8 轮广播，1028 个一字节的报；
    /// 在个人热点上是 120 个。
    public static func beaconTargets(explicitHost: String?, localAddresses: [LocalAddress], round: Int)
        -> [String]
    {
        if let explicitHost { return [explicitHost] }
        let networks = subnets(of: localAddresses)
        let own = Set(networks.map(\.address))
        var seen: Set<UInt32> = [UInt32.max]
        var broadcasts = [UInt32.max]
        for network in networks where !own.contains(network.broadcast) {
            if seen.insert(network.broadcast).inserted { broadcasts.append(network.broadcast) }
        }
        var hosts: [UInt32] = []
        for network in networks {
            let others = network.hosts.filter { !own.contains($0) }
            guard others.count <= denseSweepLimit || round % 2 == 0 else { continue }
            for candidate in others where seen.insert(candidate).inserted { hosts.append(candidate) }
        }
        return (broadcasts + hosts).map(text)
    }

    /// 收到的这个 8999 报文该不该回「准备好了」。
    ///
    /// 三个条件都满足才回：来源是目标车机（指定了地址时）或本地网段里的别的主机；
    /// 内容带 `carlifehost`；它本身不是一条「准备好了」（两台手机之间互相回弹）。
    public static func shouldAnswer(
        _ query: Data, from host: String, explicitHost: String?, localAddresses: [LocalAddress]
    ) -> Bool {
        if let explicitHost {
            guard host == explicitHost else { return false }
        } else {
            guard let source = ipv4(host), subnets(of: localAddresses).contains(where: { $0.hasHost(source) })
            else { return false }
        }
        let body = query.prefix(maxQueryBytes)
        guard String(decoding: body, as: UTF8.self).contains("carlifehost") else { return false }
        if let object = try? JSONSerialization.jsonObject(with: Data(body)) as? [String: Any],
            object["status"] as? String == "ready"
        {
            return false
        }
        return true
    }

    /// 一个要扫的本地网段：本机在其中的地址与前缀长度。
    public struct Subnet: Sendable, Hashable {
        /// 本机在这个网段里的地址。
        public let address: UInt32
        public let prefixLength: Int

        var mask: UInt32 { ~UInt32(0) << UInt32(32 - prefixLength) }
        public var network: UInt32 { address & mask }
        public var broadcast: UInt32 { network | ~mask }
        /// 网段里除网络地址与广播地址之外的全部地址（含本机）。
        public var hosts: ClosedRange<UInt32> { (network + 1)...(broadcast - 1) }

        /// `host` 是不是这个网段里的「别的主机」。
        public func hasHost(_ host: UInt32) -> Bool { hosts.contains(host) && host != address }
    }

    /// 从本机地址里挑出要扫的网段：只要局域网网卡（Wi‑Fi / 热点 / 有线），只要 /24 到 /30
    ///（更大的网段逐个地址扫代价太高；/31、/32 没有广播地址）。
    public static func subnets(of addresses: [LocalAddress]) -> [Subnet] {
        var result: [Subnet] = []
        for entry in addresses {
            guard isLocalNetworkInterface(entry.interfaceName), (24...30).contains(entry.prefixLength),
                let address = ipv4(entry.address)
            else { continue }
            let subnet = Subnet(address: address, prefixLength: entry.prefixLength)
            if !result.contains(subnet) { result.append(subnet) }
        }
        return result
    }

    /// 网卡名是不是局域网网卡。iOS：`en*`（Wi‑Fi、有线转接）、`bridge*`（个人热点）；
    /// Linux：`eth*`、`en*`、`wl*`。蜂窝（`pdp_ip*`）、VPN（`utun*`、`tun*`）等都不算。
    public static func isLocalNetworkInterface(_ name: String) -> Bool {
        ["en", "bridge", "eth", "wl"].contains { name.hasPrefix($0) }
    }

    /// 从「地址」或「地址:端口」里取出 IPv4 地址，写成标准的点分十进制（`192.168.043.077` → `192.168.43.77`）；
    /// 别的写法（主机名、IPv6）返回 nil。
    public static func ipv4Host(in endpoint: String) -> String? {
        let host = endpoint.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).first
        return host.flatMap { ipv4(String($0)) }.map(text)
    }

    static func ipv4(_ text: String) -> UInt32? {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var value: UInt32 = 0
        for part in parts {
            guard !part.isEmpty, part.count <= 3, part.allSatisfy({ $0.isASCII && $0.isNumber }),
                let octet = UInt8(part)
            else { return nil }
            value = value << 8 | UInt32(octet)
        }
        return value
    }

    static func text(_ value: UInt32) -> String {
        "\(value >> 24).\((value >> 16) & 255).\((value >> 8) & 255).\(value & 255)"
    }

    /// 回应的限流：一秒内最多回这么多次，别的设备往 8999 灌报文时不被拖着跑。
    public struct ReplyBudget: Sendable, Equatable {
        public let perSecond: Int
        private var windowStartNanos: Int64?
        private var used = 0

        public init(perSecond: Int = 32) { self.perSecond = perSecond }

        /// 现在能不能再回一次。能就记一次账。
        public mutating func take(nowNanos: Int64) -> Bool {
            if let start = windowStartNanos, nowNanos >= start, nowNanos - start < 1_000_000_000 {
                guard used < perSecond else { return false }
                used += 1
                return true
            }
            windowStartNanos = nowNanos
            used = 1
            return perSecond > 0
        }
    }
}
