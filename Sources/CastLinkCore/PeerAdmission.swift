import CastLinkPorts
import Foundation

/// 监听口上接进来的连接收不收：给对端的地址（底层报不出来时是 nil；报得出来的已经按
/// `PeerAddress.normalized` 规整过），答收还是不收。
///
/// 手机上开着的监听口，同一个网络里谁都连得进来。哪些来源算数，各种接法不一样——同机那条路只该有本机自己，
/// 调试时只该有数据线那一头，热点上只该有连在热点上的——所以由组合根给一个判断，开监听口的那一层
/// （CarPlay 接收端、浏览器接收端）只管照办，里面不写「是哪一种接法」的分支。不给就都收。
///
/// 每来一条连接问一次，在接听循环里问：要马上返回，别在里面等。
public typealias PeerAdmission = @Sendable (_ peerAddress: String?) -> Bool

/// 现成的几道判断。地址都先按 `PeerAddress.normalized` 规整再比（映射成 IPv6 的 IPv4 写回 IPv4、
/// 去掉作用域、小写）。**底层报不出对端地址的连接，这几道一概不收**：用得上它们的地方地址都报得出来，
/// 报不出来的宁可不要。
public enum PeerAdmissions {
    /// 只收这几个地址来的。
    public static func only(_ hosts: Set<String>) -> PeerAdmission {
        let allowed = Set(hosts.map(PeerAddress.normalized))
        return { peerAddress in
            guard let peerAddress else { return false }
            return allowed.contains(PeerAddress.normalized(peerAddress))
        }
    }

    /// 只收回环地址来的（`127.x.x.x`、`::1`）：连它的只能是本机上的程序，或者经数据线转发进来的。
    public static let loopbackOnly: PeerAdmission = { peerAddress in
        guard let peerAddress else { return false }
        return isLoopback(PeerAddress.normalized(peerAddress))
    }

    /// 只收本机自己来的：回环地址，和 `addresses` 此刻列出的本机地址（IPv4 的、IPv6 的都算，链路本地的在内）。
    /// 同机那条路用它——连接收端的就是这部手机自己。
    ///
    /// 本机地址每来一条连接现问，不记着：开关热点、换网之后地址会变。
    /// 监听口不限本机地址时（同机那条路就是这样，和参考实现一样），系统可能经本机的任何一个地址来连自己，
    /// IPv6 的也可能——所以两种都认。IPv6 地址按八组数比，不比写法。
    public static func thisDevice(_ addresses: any LocalAddressProvider) -> PeerAdmission {
        { peerAddress in
            guard let peerAddress else { return false }
            let peer = PeerAddress.normalized(peerAddress)
            if isLoopback(peer) { return true }
            if addresses.currentAddresses().contains(where: { PeerAddress.normalized($0.address) == peer }) {
                return true
            }
            guard let groups = PeerAddress.ipv6Groups(peer) else { return false }
            return addresses.currentIPv6Addresses().contains {
                PeerAddress.ipv6Groups(PeerAddress.normalized($0)) == groups
            }
        }
    }

    /// 只收和本机在同一个网段上的（按本机各网卡的地址和前缀长度算），外加回环地址。
    /// 浏览器接收端用它：和手机在同一个 Wi‑Fi、或者连在手机热点上的设备算数，经别的路由绕进来的不算。
    ///
    /// - Parameter counts: 本机的哪些地址算数（给的是网卡名、地址、前缀长度）。默认都算；蜂窝、VPN 那一侧的
    ///   网卡不该算——它们是不是，要看网卡，由给本机地址的那一层说了算，这里只管按它筛过的算。
    ///
    /// 同一个网段里的别的设备分不出来——共用的 Wi‑Fi 上这道判断挡不住旁人，那得靠别的（口令、逐个放行）。
    /// 本机地址每来一条连接现问。只认 IPv4。
    public static func sameSubnet(
        as addresses: any LocalAddressProvider,
        where counts: @escaping @Sendable (LocalAddress) -> Bool = { _ in true }
    ) -> PeerAdmission {
        { peerAddress in
            guard let peerAddress else { return false }
            let peer = PeerAddress.normalized(peerAddress)
            if isLoopback(peer) { return true }
            guard let peerBits = ipv4Bits(peer) else { return false }
            return addresses.currentAddresses().contains { local in
                guard counts(local), (1...32).contains(local.prefixLength),
                    let localBits = ipv4Bits(local.address)
                else { return false }
                let mask = UInt32.max << UInt32(32 - local.prefixLength)
                return peerBits & mask == localBits & mask
            }
        }
    }

    /// 回环地址：`::1`，或者 `127.x.x.x`。
    static func isLoopback(_ address: String) -> Bool {
        if let bits = ipv4Bits(address) { return bits >> 24 == 127 }
        return PeerAddress.ipv6Groups(address) == [0, 0, 0, 0, 0, 0, 0, 1]
    }

    /// 点分十进制的 IPv4 地址写成一个数。四段、每段是 0…255 的十进制数：只有数字，一到三位，除了单独一个 0
    /// 之外不以 0 开头（`010` 有的地方当八进制读）。别的写法一概不认——地址是系统给的，规范写法之外的
    /// 宁可当成不认识。
    static func ipv4Bits(_ address: String) -> UInt32? {
        let parts = address.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var bits: UInt32 = 0
        for part in parts {
            let digits = part.utf8
            // 只有数字、没有前导零、放得进一个字节：空的、超过三位的也就都不是了。
            guard digits.allSatisfy({ (0x30...0x39).contains($0) }),
                digits.count == 1 || digits.first != 0x30, let octet = UInt8(part)
            else { return nil }
            bits = bits << 8 | UInt32(octet)
        }
        return bits
    }
}

/// 监听口共用的一道门：每来一条连接问一句「收不收」，不收的数着、记一笔，由调用方关掉。
///
/// 记的量有上限：一个扫端口的能连上千次，逐条记会把现场记录淹掉——每个口头 `detailed` 条逐条记，
/// 之后每满 `every` 条记一笔。记的是哪个口、从哪儿来（`noted(_:)`：局域网里的地址记原文，别的只记类别）、
/// 这个口上第几条被拒的。没给判断的时候什么都不问、不记，都收。
public final class PeerAdmissionGate: @unchecked Sendable {
    public static let detailed = 8
    public static let every = 100

    private let topic: String
    private let admission: PeerAdmission?
    private let notes: (any DiagnosticNotes)?
    private let lock = NSLock()
    private var rejected: [String: Int] = [:]

    /// - Parameter topic: 被拒的记到哪个主题下（`carplay.receiver.rejected` 之类）。
    public init(topic: String, admission: PeerAdmission?, notes: (any DiagnosticNotes)?) {
        self.topic = topic
        self.admission = admission
        self.notes = notes
    }

    /// 这条连接收不收。不收的记一笔（有上限），由调用方关掉。
    ///
    /// - Parameter port: 它连的是哪个口，记录和计数用的名字。
    public func admits(_ transport: any Transport, on port: String) -> Bool {
        guard let admission else { return true }
        let address = transport.peerAddress.map(PeerAddress.normalized)
        if admission(address) { return true }
        let count = lock.withLock { () -> Int in
            let count = (rejected[port] ?? 0) + 1
            rejected[port] = count
            return count
        }
        if count <= Self.detailed || count % Self.every == 0 {
            notes?.note(topic, ["port": port, "from": address.map(Self.noted) ?? "unknown", "n": "\(count)"])
        }
        return false
    }

    /// 每个口上至今拒了几条。
    public var rejectedCounts: [String: Int] { lock.withLock { rejected } }

    /// 对端地址写进诊断的样子：局域网里才有的地址记原文——私有地址（`10/8`、
    /// `172.16/12`、`192.168/16`）、链路本地（`169.254/16`、`fe80::/10`）、回环（`127/8`、`::1`）；
    /// 别的一概只记 `<non-lan>`：公网地址、运营商内网（`100.64/10`）、别的 IPv6，以及任何认不出是地址的东西。
    /// 排查「谁被挡在外面」要看得到局域网里的地址；公网、运营商的地址跟着导出的诊断流出去就是泄露。
    ///
    /// 地址先按 `PeerAddress.normalized` 规整（给规整过的也行）；记下来的是规整后的写法。
    public static func noted(_ address: String) -> String {
        let address = PeerAddress.normalized(address)
        if let bits = PeerAdmissions.ipv4Bits(address) {
            let (first, second) = (bits >> 24, bits >> 16 & 0xFF)
            let lan =
                first == 127 || first == 10 || (first == 172 && (16...31).contains(second))
                || (first == 192 && second == 168) || (first == 169 && second == 254)
            return lan ? address : "<non-lan>"
        }
        if address == "::1" { return address }
        // fe80::/10：头一组是 fe80 到 febf。只认十六进制数字和冒号、不超过写全了的长度。
        let text = Array(address.utf8)
        let hex = { (byte: UInt8) in (0x30...0x39).contains(byte) || (0x61...0x66).contains(byte) }
        if (6...39).contains(text.count), text.allSatisfy({ hex($0) || $0 == 0x3A }),
            text[0] == 0x66, text[1] == 0x65, [0x38, 0x39, 0x61, 0x62].contains(text[2]), hex(text[3]),
            text[4] == 0x3A
        {
            return address
        }
        return "<non-lan>"
    }
}
