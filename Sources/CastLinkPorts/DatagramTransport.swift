import Foundation

/// 数据报的一端：IPv4 地址 + 端口。
public struct DatagramEndpoint: Sendable, Hashable, CustomStringConvertible {
    /// 点分十进制的 IPv4 地址。
    public let host: String
    public let port: UInt16

    public init(host: String, port: UInt16) {
        self.host = host
        self.port = port
    }

    public var description: String { "\(host):\(port)" }
}

/// 收到的一个数据报：内容，以及它从哪来（回信就发回这里）。
public struct DatagramPacket: Sendable, Equatable {
    public let data: Data
    public let from: DatagramEndpoint

    public init(data: Data, from: DatagramEndpoint) {
        self.data = data
        self.from = from
    }
}

public struct DatagramOptions: Sendable, Equatable {
    /// 允许向广播地址发送。不开时发广播报 `permissionDenied`。
    public var allowBroadcast: Bool
    /// 期望的内核接收缓冲区字节数（`SO_RCVBUF`）；nil 表示沿用系统默认。
    public var receiveBufferBytes: Int?

    public init(allowBroadcast: Bool = false, receiveBufferBytes: Int? = nil) {
        self.allowBroadcast = allowBroadcast
        self.receiveBufferBytes = receiveBufferBytes
    }
}

public enum DatagramError: Error, Sendable, Equatable {
    /// 套接字已关闭。
    case closed
    /// 端口已被本机的另一个套接字占着。
    case addressInUse
    /// 系统不允许（没开广播就发广播；iOS 上没有组播权限时发广播）。
    case permissionDenied
    /// 目的地址不是合法的 IPv4 地址。
    case invalidEndpoint(String)
    /// 其余发送失败；文本只供诊断。
    case sendFailed(String)
}

/// 一个已绑定的数据报套接字（UDP，IPv4）。
public protocol DatagramSocket: Sendable {
    /// 实际绑定的端口（绑定时给 0 的话，这里是系统分配的那个）。
    var localPort: UInt16 { get }
    /// 收到的数据报，一报一项，不合并、不拆分。套接字关闭时流结束。
    /// 对方发得比这边收得快时系统会丢报（UDP 本来如此）：要可靠就得自己在上层确认、重发。
    var incoming: AsyncStream<DatagramPacket> { get }
    /// 发一个数据报。发往没人收的地址不报错——UDP 不保证送达。
    func send(_ data: Data, to destination: DatagramEndpoint) async throws
    /// 关闭；返回时端口已释放，可以立刻重新绑定。可重复调用。
    func close() async
}

/// 数据报端口：无连接的小报文收发。真实 = BSD UDP 套接字；仿真 = 内存里的虚拟网络。
///
/// 用在发现这类场景（CarLife 的 7999 信标与 8999 查询应答）。契约由 `DatagramContract` 逐条验证。
public protocol DatagramFabric: Sendable {
    /// 在本机全部 IPv4 网卡上绑定一个端口；`port` 为 0 表示由系统分配。
    func bind(port: UInt16, options: DatagramOptions) throws -> any DatagramSocket
}
