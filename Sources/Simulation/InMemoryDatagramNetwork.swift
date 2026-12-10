import CastLinkPorts
import Foundation

/// 内存里的虚拟局域网：数据报端口的仿真实现。
///
/// 每台主机（手机、车机……）各有一个 `Host`，它就是那台主机上的 `DatagramFabric`，
/// 同时给出那台主机的本机地址。主机之间单播、广播互通，各有各的端口空间。
public final class InMemoryDatagramNetwork: @unchecked Sendable {
    private let lock = NSLock()
    private var sockets: [SocketKey: Socket] = [:]
    private var hosts: [String: Int] = [:]
    private var broadcastDenied: Set<String> = []
    private var nextEphemeral: [String: UInt16] = [:]

    private struct SocketKey: Hashable {
        let host: String
        let port: UInt16
    }

    public init() {}

    /// 接入一台主机。`prefixLength` 是它所在网段的前缀长度；`interfaceName` 是它报告本机地址时用的网卡名
    ///（默认 `en0`，即 iPhone 的 Wi‑Fi 网卡）。
    public func host(_ address: String, prefixLength: Int = 24, interfaceName: String = "en0") -> Host {
        lock.withLock { hosts[address] = prefixLength }
        return Host(network: self, address: address, prefixLength: prefixLength, interfaceName: interfaceName)
    }

    /// 此刻开着的套接字数。测试据此确认用完都关了。
    public var activeSocketCount: Int { lock.withLock { sockets.count } }

    /// 让某台主机发不了广播（iOS 上没有组播权限时就是这样），单播不受影响。
    public func denyBroadcast(from address: String) {
        lock.withLock { _ = broadcastDenied.insert(address) }
    }

    /// 一台主机上的数据报端口。
    public final class Host: DatagramFabric, LocalAddressProvider, @unchecked Sendable {
        private let network: InMemoryDatagramNetwork
        public let address: String
        public let prefixLength: Int
        public let interfaceName: String

        fileprivate init(
            network: InMemoryDatagramNetwork, address: String, prefixLength: Int, interfaceName: String
        ) {
            self.network = network
            self.address = address
            self.prefixLength = prefixLength
            self.interfaceName = interfaceName
        }

        public func bind(port: UInt16, options: DatagramOptions) throws -> any DatagramSocket {
            try network.bind(host: address, port: port, options: options)
        }

        public func currentAddresses() -> [LocalAddress] {
            [LocalAddress(interfaceName: interfaceName, address: address, prefixLength: prefixLength)]
        }
    }

    private func bind(host: String, port: UInt16, options: DatagramOptions) throws -> Socket {
        try lock.withLock {
            var chosen = port
            if port == 0 {
                var candidate = nextEphemeral[host] ?? 49152
                while sockets[SocketKey(host: host, port: candidate)] != nil {
                    candidate = candidate == UInt16.max ? 49152 : candidate + 1
                }
                nextEphemeral[host] = candidate == UInt16.max ? 49152 : candidate + 1
                chosen = candidate
            } else if sockets[SocketKey(host: host, port: port)] != nil {
                throw DatagramError.addressInUse
            }
            let socket = Socket(network: self, host: host, port: chosen, options: options)
            sockets[SocketKey(host: host, port: chosen)] = socket
            return socket
        }
    }

    private func release(_ socket: Socket) {
        lock.withLock {
            let key = SocketKey(host: socket.host, port: socket.localPort)
            if sockets[key] === socket { sockets[key] = nil }
        }
    }

    /// 把一个数据报送到它该去的套接字（可能一个都没有）。
    private func deliver(_ data: Data, from sender: Socket, to destination: DatagramEndpoint) throws {
        guard let target = Self.ipv4(destination.host) else {
            throw DatagramError.invalidEndpoint(destination.host)
        }
        // 发给回环地址：留在本机，对方看到的来源也是回环地址。
        let isLoopback = target >> 24 == 127
        let receivers: [Socket] = try lock.withLock {
            guard let senderPrefix = hosts[sender.host], let source = Self.ipv4(sender.host) else {
                return []
            }
            let mask: UInt32 = senderPrefix == 0 ? 0 : ~UInt32(0) << UInt32(32 - senderPrefix)
            let isBroadcast = target == UInt32.max || (senderPrefix < 31 && target == (source | ~mask))
            guard isBroadcast else {
                let host = isLoopback ? sender.host : destination.host
                return sockets[SocketKey(host: host, port: destination.port)].map { [$0] } ?? []
            }
            guard sender.options.allowBroadcast, !broadcastDenied.contains(sender.host) else {
                throw DatagramError.permissionDenied
            }
            // 广播到同一网段里绑着该端口的每个套接字——和真实网络一样，发的人自己若也绑着这个端口，同样收得到。
            return sockets.values.filter { candidate in
                guard candidate.localPort == destination.port, let address = Self.ipv4(candidate.host) else {
                    return false
                }
                return address & mask == source & mask
            }
        }
        let packet = DatagramPacket(
            data: data,
            from: DatagramEndpoint(host: isLoopback ? destination.host : sender.host, port: sender.localPort))
        for receiver in receivers { receiver.receive(packet) }
    }

    static func ipv4(_ text: String) -> UInt32? {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var value: UInt32 = 0
        for part in parts {
            guard let octet = UInt8(part) else { return nil }
            value = value << 8 | UInt32(octet)
        }
        return value
    }

    private final class Socket: DatagramSocket, @unchecked Sendable {
        let host: String
        let localPort: UInt16
        let options: DatagramOptions
        let incoming: AsyncStream<DatagramPacket>
        private let continuation: AsyncStream<DatagramPacket>.Continuation
        private let network: InMemoryDatagramNetwork
        private let lock = NSLock()
        private var closed = false

        init(network: InMemoryDatagramNetwork, host: String, port: UInt16, options: DatagramOptions) {
            self.network = network
            self.host = host
            self.localPort = port
            self.options = options
            var made: AsyncStream<DatagramPacket>.Continuation!
            incoming = AsyncStream { made = $0 }
            continuation = made
        }

        func receive(_ packet: DatagramPacket) { continuation.yield(packet) }

        func send(_ data: Data, to destination: DatagramEndpoint) async throws {
            guard !lock.withLock({ closed }) else { throw DatagramError.closed }
            try network.deliver(data, from: self, to: destination)
        }

        func close() async {
            let first = lock.withLock {
                defer { closed = true }
                return !closed
            }
            guard first else { return }
            network.release(self)
            continuation.finish()
        }
    }
}
