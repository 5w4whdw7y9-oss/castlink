import Foundation

/// 可靠字节流传输抽象。真实实现=NWConnection；仿真实现=InMemoryTransport。
/// 用 AsyncStream 暴露入站数据，便于 `for await` 消费。
public protocol Transport: Sendable {
    /// 发送一段字节。抛错表示连接已不可用。
    ///
    /// 调用它的任务被取消时（真实适配器，`TransportContract` 验）：写得动的照常写完并成功；卡在对端不收上的
    /// 在 1 秒内返回并抛错。那条消息可能只发出去一半，所以连接随之作废——之后的 `send` 抛错，`incoming` 结束。
    /// 例外是一个字节都还没写的（排在别的 `send` 后面）：抛 `CancellationError`，连接不受影响。
    func send(_ data: Data) async throws
    /// 入站字节流。连接关闭时流结束。
    var incoming: AsyncStream<Data> { get }
    /// 主动关闭连接。之前已经返回的 `send` 发出的数据照常送达；这时还卡在对端不收上的 `send` 在 1 秒内抛错返回。
    func close() async
    /// 对端的 IP 地址；拿不到时为 nil（没有地址概念的实现、包装层没转给里层时就是 nil）。
    ///
    /// 入站连接给的是对端的来源地址，出站连接给的是实际连到的地址。写法见 `PeerAddress.normalized`：
    /// 不带端口、不带作用域，经双栈套接字进来的 IPv4 对端写成 IPv4 的样子。连接关闭之后仍然读得到。
    /// 上层拿它判断「连进来的是不是我邀请的那一台」；为 nil 时上层无从判断，只能照单全收。
    var peerAddress: String? { get }
    /// 这条连接要是我们自己判死关掉的——有数据在途，而对端一个时限里一点都不收——给出判死那一刻已经卡了
    /// 多少毫秒；别的情形都是 nil（还开着、对端关的、调用方 `close()` 的、任务取消造成的）。
    ///
    /// 上层收到 `closed` 时分不出是谁关的；车机下电、网络断在半路时多半就是这一种（实车上有一趟：车机
    /// 什么都不收了，5 秒后是我们自己关的，记录里看不出来）。没有这个概念的实现
    /// （仿真的、包装层没转给里层时）是 nil。
    var sendStalledMillis: Int? { get }
    /// 暂停或恢复从底层套接字读取入站数据（用于将消费端积压经 TCP 接收窗口反压回对端）。
    /// 默认空实现；仅支持真实套接字反压的适配器覆写。
    func setReadingPaused(_ paused: Bool)
    /// 这条连接是本进程里第几条建起来的（`TransportOrder`）：所有连接排一个先后，数小的早。监听口接进来的
    /// 连接在被接进来的那一刻编号，所以两条接进来的连接谁先到，比这个数就行——不同监听口上的也能比。
    /// 说不出来的是 nil（没编号的实现、包装层没转给里层时）。
    ///
    /// 「谁先到」光看从监听口的流里取出来的先后是不够的：没取的那几条排在各自的流里，隔着流比不出来。
    /// 上层拿它认「这一条比那一条早到」（亿连握手：比这一次的业务口第二条还早连在控制口上的，不可能是
    /// 这一次的）；两条里有一条是 nil 就无从比，上层只能当作没有这回事。
    ///
    /// 能指望到什么程度（`TransportContract.acceptedConnectionsAreNumberedInOrder`）：一条接进来、被取走之后
    /// 才连上来的另一条，号一定比它大。仿真的内存连接在「连上」的那一刻编号，先后是准的。真套接字是适配器
    /// 把它从系统手里接过来的那一刻编号，各监听口各接各的——两条几乎同时到不同的监听口时，谁的号小不一定。
    /// 所以只能拿它断「因果上隔得开」的先后，不能拿它排两条差不多同时到的。
    var establishedOrder: UInt64? { get }
}

extension Transport {
    public var peerAddress: String? { nil }
    public var sendStalledMillis: Int? { nil }
    public func setReadingPaused(_ paused: Bool) {}
    public var establishedOrder: UInt64? { nil }
}

/// `Transport.establishedOrder` 的发号处：一个进程一个，从 1 起，每建一条连接取一个。
public enum TransportOrder {
    private static let counter = Counter()

    /// 取下一个号。建连接对象的那一刻取（接进来的连接：接进来的那一刻）。
    public static func next() -> UInt64 { counter.next() }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var issued: UInt64 = 0

        func next() -> UInt64 {
            lock.withLock {
                issued += 1
                return issued
            }
        }
    }
}

/// `Transport.peerAddress` 的写法。
public enum PeerAddress {
    /// 把系统给的地址文本规整成约定的写法，方便上层直接比较字符串：
    /// - 去掉作用域（`fe80::1%en0` → `fe80::1`）；
    /// - 映射成 IPv6 的 IPv4 地址写回 IPv4（`::ffff:192.168.1.5` → `192.168.1.5`）；
    /// - 字母小写。
    public static func normalized(_ text: String) -> String {
        var address = text.lowercased()
        if let percent = address.firstIndex(of: "%") { address = String(address[..<percent]) }
        let prefix = "::ffff:"
        if address.hasPrefix(prefix) {
            let rest = address.dropFirst(prefix.count)
            let parts = rest.split(separator: ".", omittingEmptySubsequences: false)
            if parts.count == 4, parts.allSatisfy({ UInt8($0) != nil }) { return String(rest) }
        }
        return address
    }

    /// IPv6 地址文字写法的八组数；不是 IPv6 地址（含带点的写法、带作用域的）是 nil。
    ///
    /// 同一个地址有好几种写法（`fe80::1`、`fe80:0:0:0:0:0:0:1`、大小写），比较两个 IPv6 地址要比这八组数，
    /// 不能比字符串。作用域先用 `normalized` 去掉再给进来。
    public static func ipv6Groups(_ text: String) -> [UInt16]? {
        func groups(_ part: Substring) -> [UInt16]? {
            guard !part.isEmpty else { return [] }
            var result: [UInt16] = []
            for piece in part.split(separator: ":", omittingEmptySubsequences: false) {
                guard (1...4).contains(piece.utf8.count), let value = UInt16(piece, radix: 16),
                    piece.utf8.allSatisfy({ byte in
                        (0x30...0x39).contains(byte) || (0x41...0x46).contains(byte)
                            || (0x61...0x66).contains(byte)
                    })
                else { return nil }
                result.append(value)
            }
            return result
        }
        guard text.contains(":") else { return nil }
        guard let gap = text.range(of: "::") else {
            guard let all = groups(text[...]), all.count == 8 else { return nil }
            return all
        }
        // `::` 只能出现一次，顶替至少一组 0。
        let tail = text[gap.upperBound...]
        guard !tail.contains("::"), !tail.hasPrefix(":"), let head = groups(text[..<gap.lowerBound]),
            let rest = groups(tail), head.count + rest.count <= 7
        else { return nil }
        return head + [UInt16](repeating: 0, count: 8 - head.count - rest.count) + rest
    }
}

/// 监听端：接受入站连接。真实=NWListener；仿真=内存监听。
public protocol TransportListener: Sendable {
    /// 新连接流。
    var connections: AsyncStream<any Transport> { get }
    /// 监听端口（仿真里是逻辑端口）。
    var port: UInt16 { get }
    func close() async
    /// 这个监听口要是**自己没了**的（不是谁叫它关的），是哪一种；还开着、被 `close()` 关掉的是 nil。
    ///
    /// 连接流结束有两种来历：使用方自己关的，和监听口坏了（App 在后台被系统挂起、监听口被收回之后就可能
    /// 这样）。后一种使用方不重新监听的话这个端口就永远没人听——连接流结束之后读一下这里，不是 nil 就得
    /// 重新监听或者把话说清楚。没有这个概念的实现（仿真的、包装层没转给里层时）
    /// 是 nil。
    var lost: TransportListenerLoss? { get }
}

extension TransportListener {
    public var lost: TransportListenerLoss? { nil }
}

/// 监听口自己没了的两种情形。
public enum TransportListenerLoss: String, Sendable, Equatable {
    /// 系统说监听器坏了。
    case failed
    /// 系统说在等网络，过了宽限还没回来。
    case gaveUpWaiting
}

/// 传输层错误。
public enum TransportError: Error, Sendable, Equatable {
    case closed
    case refused
    case timedOut
    /// 本地地址已被占用。
    ///
    /// `listen`：这个地址和端口上已经有一个监听口（本进程上一条会话没放干净的，或者别的应用的）。
    /// 上层据此才能说「端口被其他应用占用」；别的监听失败（地址不属于本机、格式不对、没有权限）仍是 `refused`。
    ///
    /// `connect`：系统给这条连接配的本地地址和端口正被另一条连接占着。少见，一般隔一会儿重试就好
    /// （Network.framework 上实测到过：刚关掉一条从某个 `地址:端口` 接进来的连接，紧接着又连出去到同一个
    /// `地址:端口`，系统把新连接配到了旧连接的流上）。
    case addressInUse
}
