import CastLinkPorts
import Foundation

#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(Darwin)
import Darwin
#endif

/// 本机地址端口的真实实现：读系统的网卡列表（`getifaddrs`），Linux 与 Apple 平台通用。
public struct SystemLocalAddresses: LocalAddressProvider {
    public init() {}

    public func currentAddresses() -> [LocalAddress] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }

        var found: [LocalAddress] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            let flags = Int32(entry.pointee.ifa_flags)
            guard flags & Int32(IFF_UP) != 0, flags & Int32(IFF_LOOPBACK) == 0,
                let socketAddress = entry.pointee.ifa_addr, Int32(socketAddress.pointee.sa_family) == AF_INET,
                let address = Self.dottedQuad(socketAddress)
            else { continue }
            let prefix = entry.pointee.ifa_netmask.flatMap(Self.rawIPv4).map { $0.nonzeroBitCount } ?? 32
            found.append(
                LocalAddress(
                    interfaceName: String(cString: entry.pointee.ifa_name), address: address,
                    prefixLength: prefix))
        }
        return found.sorted { ($0.interfaceName, $0.address) < ($1.interfaceName, $1.address) }
    }

    public func currentIPv6Addresses() -> [String] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }

        var found: Set<String> = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            let flags = Int32(entry.pointee.ifa_flags)
            guard flags & Int32(IFF_UP) != 0, flags & Int32(IFF_LOOPBACK) == 0,
                let socketAddress = entry.pointee.ifa_addr,
                Int32(socketAddress.pointee.sa_family) == AF_INET6,
                let address = Self.ipv6Text(socketAddress)
            else { continue }
            found.insert(address)
        }
        return found.sorted()
    }

    /// IPv6 套接字地址写成文字，不带作用域。
    private static func ipv6Text(_ pointer: UnsafeMutablePointer<sockaddr>) -> String? {
        var address = pointer.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
        // 苹果平台的网卡列表把链路本地地址所在网卡的编号塞在地址的第 3、4 个字节里（`fe80::1` 成了 `fe80:b::1`），
        // 和连接上报的对端地址对不上。链路本地地址这两个字节本来就该是 0，清掉。
        withUnsafeMutableBytes(of: &address) { bytes in
            if bytes[0] == 0xFE, bytes[1] & 0xC0 == 0x80 {
                bytes[2] = 0
                bytes[3] = 0
            }
        }
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(AF_INET6, &address, &buffer, socklen_t(INET6_ADDRSTRLEN)) != nil else { return nil }
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// IPv4 套接字地址里的 32 位地址（网络字节序原样）。
    private static func rawIPv4(_ pointer: UnsafeMutablePointer<sockaddr>) -> UInt32 {
        pointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
    }

    private static func dottedQuad(_ pointer: UnsafeMutablePointer<sockaddr>) -> String? {
        var address = pointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &address, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil else { return nil }
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}
