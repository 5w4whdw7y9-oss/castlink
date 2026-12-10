import CastLinkCore
import CastLinkPorts
import Foundation

/// 反连进来的连接接不接：给出对端的地址（底层报不出来时是 nil）和这次邀请的车机端点（`地址:端口`）。
///
/// 三个监听口开着的时候，同一个网络里谁都连得进来；握手把先连进来的当成车机，画面就发给它了。所以只认
/// 被邀请的那一台，别的地址连进来的关掉。这个判断由组合根给——比如经数据线进来的连接，对端是本机的回环
/// 地址，那条路要用它自己的判断；宿里不写「是哪一种接法」的分支。
public typealias EasyConnCallbackAdmission = @Sendable (_ peerAddress: String?, _ invited: String) -> Bool

extension EasyConnReverseSink {
    /// 手机对车机那条路用的判断：只接来自被邀请地址的连接。（宿的默认是不核对，由组合根把它交进来。）
    ///
    /// 两种情形无从判断，照单全收（和没有这道判断时一样）：底层报不出对端地址；邀请的端点不是 IPv4 地址
    /// （主机名——系统把它解析成了哪个地址，这里不知道）。地址按数比较，对端地址先按
    /// `PeerAddress.normalized` 规整（映射成 IPv6 的 IPv4 写回 IPv4）。
    public static let admitsOnlyTheInvitedAddress: EasyConnCallbackAdmission = { peerAddress, invited in
        guard let peerAddress, let host = EasyConnReverseSink.ipv4Host(of: invited),
            let wanted = EasyConnReverseSink.ipv4Octets(host)
        else { return true }
        return EasyConnReverseSink.ipv4Octets(PeerAddress.normalized(peerAddress)) == wanted
    }

    /// IPv4 地址的四个数；不是 IPv4 地址返回 nil。
    static func ipv4Octets(_ host: String) -> [UInt8]? {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        let octets = parts.compactMap { UInt8($0) }
        return parts.count == 4 && octets.count == 4 ? octets : nil
    }
}

/// 一次握手里三个监听口共用的一道门：连进来的连接逐条过它，接的数进各口「交给握手几条」，
/// 不接的当场关掉、数进「挡掉几条」，头几条各记一笔（之后的只计数，免得有人反复来连把记录写满）。
///
/// 不接的有两种，分开数、分开记：
/// - **别的地址来的**（`admission` 说不接）：「挡掉」。
/// - **该接的那一方来的、但来得太早**（见 `ignoreEarlierCallbacks`）：「作废」。
final class CallbackGate: @unchecked Sendable {
    /// 最多为几条被挡掉的连接各记一笔；作废的也是最多这么几笔。
    static let notedRejections = 3

    private let lock = NSLock()
    private var rejections = 0
    private var staleCallbacks = 0
    private var admissions: [Int: Int] = [:]
    /// 别的口上比这一条早建起来的不认（`ignoreEarlierCallbacks`）。还没定下、或者定不了，是 nil。
    private var boundary: (order: UInt64, port: Int)?
    private let invited: String
    private let admission: EasyConnCallbackAdmission
    private let note: @Sendable (_ port: Int, _ from: String) -> Void
    private let noteStale: @Sendable (_ port: Int, _ nth: Int) -> Void

    /// - Parameters:
    ///   - invited: 这次邀请的车机端点（`地址:端口`），原样交给 `admission`。
    ///   - note: 为一条被挡掉的连接记一笔：它连的是哪个口、从哪个地址来（报不出来时是 "unknown"）。
    ///   - stale: 为一条被作废的连接记一笔：它连的是哪个口、是这次握手里作废的第几条。
    init(
        invited: String, admission: @escaping EasyConnCallbackAdmission,
        note: @escaping @Sendable (_ port: Int, _ from: String) -> Void,
        stale: @escaping @Sendable (_ port: Int, _ nth: Int) -> Void = { _, _ in }
    ) {
        self.invited = invited
        self.admission = admission
        self.note = note
        self.noteStale = stale
    }

    /// 一共挡掉了几条。
    var rejected: Int { lock.withLock { rejections } }

    /// `port` 这个口上交给握手的有几条。
    func admitted(on port: Int) -> Int { lock.withLock { admissions[port, default: 0] } }

    /// `port` 上的这一条，是这一次握手里别的口开始连之前的最后一条（亿连：业务口的第二条）。从此别的口上
    /// **比它早建起来的**连接不认——`admit` 里关掉、记一笔，不数进「交给握手几条」。
    ///
    /// 车机是严格分阶段反连的（业务口两条都握完才连控制口，控制口握完才连视频口），所以比业务口第二条还早
    /// 连上控制口、视频口的，不可能是这一次的：是它上一次会话留下的。监听口按「谁排在前头」交连接，不认
    /// 的话握手取到的就是那一条。
    ///
    /// 谁早谁晚比的是 `Transport.establishedOrder`（接进来的那一刻编的号，不同监听口上的也能比），不是
    /// 「从流里取出来的先后」，所以不看这一步是什么时候调的、那几条取没取。这一条说不出自己的号时
    /// 这一步不起作用；别的口上说不出号的连接照常接。
    ///
    /// 不会把这一次的认成早到的：这一次的控制口是车机收到我们在业务口第二条上的应答之后才连的，而那个
    /// 应答要等这一条被取走、读循环起来才发得出——这一条编号在前，因果上隔着一个来回。反过来，真套接字上
    /// 一条旧连接和业务口第二条要是几乎同时到，旧的那条可能编在后面、漏过去；那样只是回到没有这一步时的
    /// 样子（旧连接实际上早到至少一整轮业务口握手）。
    func ignoreEarlierCallbacks(than transport: any Transport, on port: Int) {
        let order = transport.establishedOrder
        lock.withLock { boundary = order.map { (order: $0, port: port) } }
    }

    /// 这条连进 `port` 的连接接不接。不接的在这里关掉——先记数、记一笔，再关：对端看到连接被关的时候，
    /// 这一笔已经在记录里了。
    func admit(_ transport: any Transport, on port: Int) async -> Bool {
        let from = transport.peerAddress
        guard admission(from, invited) else {
            let count = lock.withLock { () -> Int in
                rejections += 1
                return rejections
            }
            if count <= Self.notedRejections { note(port, from ?? "unknown") }
            await transport.close()
            return false
        }
        let order = transport.establishedOrder
        let stale = lock.withLock { () -> Int? in
            guard let boundary, port != boundary.port, let order, order < boundary.order else {
                admissions[port, default: 0] += 1
                return nil
            }
            staleCallbacks += 1
            return staleCallbacks
        }
        guard let stale else { return true }
        if stale <= Self.notedRejections { noteStale(port, stale) }
        await transport.close()
        return false
    }
}

/// 套在监听口外面的门：使用方来取连接时才从里面的监听口取，被门挡掉的关掉、接着取下一条。
///
/// 不抢先取：没被取走的连接仍旧留在里面的监听口手里，关闭时由它关掉（传输契约「没被取走的连接由监听口
/// 关掉」），这里不另攒一份。代价是握手还没轮到的口上，陌生连接要等到轮到它、或监听口关闭时才被关。
final class GatedListener: TransportListener, @unchecked Sendable {
    let connections: AsyncStream<any Transport>
    let port: UInt16
    private let base: any TransportListener

    /// - Parameter port: 这个口在协议里的端口号，记数和记录用（不取 `base.port`：仿真里那是逻辑端口）。
    init(_ base: any TransportListener, port: Int, gate: CallbackGate) {
        self.base = base
        self.port = base.port
        let source = ConnectionSource(base.connections)
        connections = AsyncStream(unfolding: {
            while let transport = await source.next() {
                if await gate.admit(transport, on: port) { return transport }
            }
            return nil
        })
    }

    func close() async { await base.close() }
}

/// 里面那个监听口的连接流的迭代器。同一时刻只有一方在取（握手按通道一条一条地等），所以不加锁。
private final class ConnectionSource: @unchecked Sendable {
    private var iterator: AsyncStream<any Transport>.Iterator

    init(_ stream: AsyncStream<any Transport>) { iterator = stream.makeAsyncIterator() }

    func next() async -> (any Transport)? { await iterator.next() }
}
