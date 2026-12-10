import Foundation

/// 本机某块网卡上的一个 IPv4 地址。
public struct LocalAddress: Sendable, Hashable {
    /// 网卡名，如 `en0`、`bridge100`、`wlan0`。
    public let interfaceName: String
    /// 点分十进制的 IPv4 地址。
    public let address: String
    /// 子网前缀长度（24 即掩码 255.255.255.0）。
    public let prefixLength: Int

    public init(interfaceName: String, address: String, prefixLength: Int) {
        self.interfaceName = interfaceName
        self.address = address
        self.prefixLength = prefixLength
    }
}

extension LocalAddress {
    /// 这块网卡的网段里有没有这个主机（点分十进制的 IPv4 地址；主机名、IPv6、写得不对的都答没有）。
    public func subnetContains(_ host: String) -> Bool {
        guard (1...32).contains(prefixLength), let own = Self.ipv4(address), let other = Self.ipv4(host)
        else { return false }
        let mask = UInt32.max << UInt32(32 - prefixLength)
        return own & mask == other & mask
    }

    /// 「主机:端口」里的主机；没有冒号的原样给回。
    public static func host(ofEndpoint endpoint: String) -> String {
        endpoint.lastIndex(of: ":").map { String(endpoint[..<$0]) } ?? endpoint
    }

    /// 四段、每段 0…255 的十进制数（除了单独一个 0 不以 0 开头）写成一个数；别的写法为 nil。
    private static func ipv4(_ text: String) -> UInt32? {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var value: UInt32 = 0
        for part in parts {
            guard !part.isEmpty, part.count <= 3, part.allSatisfy({ $0.isASCII && $0.isNumber }),
                part.count == 1 || part.first != "0", let octet = UInt32(part), octet <= 255
            else { return nil }
            value = value << 8 | octet
        }
        return value
    }

    /// 这个地址在哪一类网络上。用的地方按它定能不能写出地址、能不能拿它连车机；
    /// 地址本身一个不少地留着（只收本机来的连接那道门要全部本机地址）。
    ///
    /// 光看地址段分不出蜂窝（运营商也会分 `10.x`），所以先看网卡名：苹果平台的蜂窝是 `pdp_ip*`，VPN 是 `utun*`、
    /// `ipsec*`、`ppp*`；别的平台常见的蜂窝 `rmnet*`、`wwan*`、`ccmni*` 和隧道 `tun*`、`wg*` 也算上。网卡名认不出的
    /// 再看地址段：私有地址段是局域网，`169.254/16` 是链路本地，`127/8` 是回环，别的（公网、运营商的 `100.64/10`）都不是。
    public enum Kind: String, Sendable, Hashable {
        /// 局域网：私有地址段、网卡不是蜂窝或 VPN。车机能连到的只有这一种。
        case lan
        /// 链路本地：没拿到地址时系统自己配的。
        case linkLocal
        case loopback
        /// 蜂窝：地址是运营商分的。
        case cellular
        /// VPN 隧道。
        case vpn
        /// 公网等别的地址。
        case publicAddress = "public"
    }

    public var kind: Kind {
        let name = interfaceName.lowercased()
        if Self.cellularInterfaces.contains(where: name.hasPrefix) { return .cellular }
        if Self.tunnelInterfaces.contains(where: name.hasPrefix) { return .vpn }
        let octets = address.split(separator: ".").compactMap { UInt8($0) }
        guard octets.count == 4 else { return .publicAddress }
        switch (octets[0], octets[1]) {
        case (127, _): return .loopback
        case (169, 254): return .linkLocal
        case (10, _), (192, 168), (172, 16...31): return .lan
        default: return .publicAddress
        }
    }

    /// 诊断里能不能写出地址原文：局域网、链路本地、回环能（排查要用）；蜂窝、VPN、公网不能，只写 `categoryText`。
    public var addressMayBeWritten: Bool {
        switch kind {
        case .lan, .linkLocal, .loopback: return true
        case .cellular, .vpn, .publicAddress: return false
        }
    }

    /// 不写地址时的写法：类别和网卡名，如 `<cellular> pdp_ip0`。
    public var categoryText: String { "<\(kind.rawValue)> \(interfaceName)" }

    /// 诊断里的写法：`192.168.1.23 en0`；不能写地址的写 `categoryText`。
    public var diagnosticText: String { addressMayBeWritten ? "\(address) \(interfaceName)" : categoryText }

    private static let cellularInterfaces = ["pdp_ip", "rmnet", "wwan", "ccmni"]
    private static let tunnelInterfaces = ["utun", "ipsec", "ppp", "tun", "wg"]
}

/// 本机地址端口：此刻本机有哪些可用的 IPv4 地址。真实 = 系统的网卡列表；仿真 = 脚本化。
///
/// 用途是告诉用户「在车机浏览器里打开 `http://<这个地址>:<端口>`」。约定：只列已启用网卡上的
/// IPv4 地址，不含回环地址；顺序按网卡名、再按地址，稳定不跳。
public protocol LocalAddressProvider: Sendable {
    func currentAddresses() -> [LocalAddress]

    /// 此刻本机各网卡上的 IPv6 地址（文字写法，不带 `%网卡` 的尾巴；链路本地的也在内，回环的不在）。
    ///
    /// 只给「连进来的是不是本机自己」那道判断用（`PeerAdmissions.thisDevice`）：监听口不限本机地址之后，
    /// 本机可能经自己的 IPv6 地址来连自己。不给用户看，不拿它连车机，也不进诊断。不实现就是没有。
    func currentIPv6Addresses() -> [String]
}

extension LocalAddressProvider {
    public func currentIPv6Addresses() -> [String] { [] }
}
