import CastLinkPorts

/// 同机车载界面要告诉手机「到哪个地址来连」——那个地址就是手机自己在局域网里的地址。
/// 这里只管从本机现有的地址里挑一个，不碰系统接口（Linux 上照样编、照样测）。
public enum SameDeviceLocalAddress {
    /// 挑中的地址，和它是哪一类。写进诊断的是类别和网卡名，不是地址本身。
    public struct Choice: Sendable, Equatable {
        public enum Kind: String, Sendable, Equatable {
            /// 手机开着个人热点，用的是它在热点网段里的地址。
            case hotspot
            /// 手机连着一个 Wi‑Fi，用的是 Wi‑Fi 那块网卡（`en0`）的地址。
            case wifi
            case other
        }

        public let address: String
        public let interfaceName: String
        public let kind: Kind

        public init(address: String, interfaceName: String, kind: Kind) {
            self.address = address
            self.interfaceName = interfaceName
            self.kind = kind
        }
    }

    /// 手机开着个人热点时，它自己在热点网段里的地址（iOS 的个人热点固定用这个网段）。
    public static let personalHotspotAddress = "172.20.10.1"

    /// 挑哪个，按这个次序：
    /// 1. Wi‑Fi 那块网卡（`en0`）的地址在，就用它：连着 Wi‑Fi 时走已真机验证的 Wi‑Fi 路径并带上 Wi‑Fi 凭据，
    ///    哪怕手机同时开着个人热点也不被切去热点路径并剥掉凭据。
    /// 2. 没连 Wi‑Fi 但个人热点的地址（`172.20.10.1`）在，走个人热点路径（不带 Wi‑Fi 参数）。
    /// 3. 其余局域网网卡里按网卡名排在最前的那个。
    ///
    /// 只用局域网的地址（`LocalAddress.kind == .lan`）：蜂窝、VPN 网卡上的不要，不把车载界面的口开在运营商或隧道的
    /// 网络上；自动分配的链路本地地址（`169.254.x.x`）也不要，拿到它说明这块网卡没连上网。
    /// 一个能用的都没有时返回 nil。
    public static func choose(among addresses: [LocalAddress]) -> Choice? {
        let usable = addresses.filter { $0.kind == .lan }
        if let wifi = usable.first(where: { $0.interfaceName == "en0" }) {
            return Choice(address: wifi.address, interfaceName: wifi.interfaceName, kind: .wifi)
        }
        if let hotspot = usable.first(where: { $0.address == personalHotspotAddress }) {
            return Choice(address: hotspot.address, interfaceName: hotspot.interfaceName, kind: .hotspot)
        }
        return usable.min { ($0.interfaceName, $0.address) < ($1.interfaceName, $1.address) }.map {
            Choice(address: $0.address, interfaceName: $0.interfaceName, kind: .other)
        }
    }

    public static func preferred(among addresses: [LocalAddress]) -> String? {
        choose(among: addresses)?.address
    }

    /// 手机当前 Wi‑Fi（`en0`）的 IPv4 子网里是否已经包含目标接收端（`"<IPv4>:<端口>"`）。
    ///
    /// 命中说明手机此刻就在要投的那台车机的 Wi‑Fi 上（如车机热点 `192.168.43.1:10930` 对应
    /// `en0 = 192.168.43.65/24`），不按「换网」抢先在 1.5 s 踢断 Wi‑Fi 也不做开投前 `prehold`；
    /// 非 IPv4 端点（如车机浏览器、蓝牙暂定接收端）或 `en0` 不在同一子网（如个人热点旧址）返回 `false`。
    public static func receiverIsOnCurrentWiFi(
        endpoint: String?, among addresses: [LocalAddress]
    ) -> Bool {
        guard let host = SameDeviceRouteProbeRecord.parseEndpoint(endpoint)?.host,
            let peer = parseIPv4(host)
        else { return false }
        return addresses.contains { local in
            guard local.kind == .lan, local.interfaceName == "en0",
                (1...32).contains(local.prefixLength),
                let own = parseIPv4(local.address)
            else { return false }
            let mask = UInt32.max << UInt32(32 - local.prefixLength)
            return (own & mask) == (peer & mask)
        }
    }

    private static func parseIPv4(_ host: String) -> UInt32? {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var value: UInt32 = 0
        for part in parts {
            guard let octet = UInt8(part) else { return nil }
            value = (value << 8) | UInt32(octet)
        }
        return value
    }
}
