import CastLinkPorts
import Foundation

/// 内存传输：把两个端点在同进程内对接。
/// 配对时固定好对端的投递句柄（`AsyncStream.Continuation`，本身 Sendable），`send` 直接向对端 yield，
/// `close` 结束自己的入站流。唯一要记的状态是「自己这一头关了没有」：关了之后再发要抛错（见 `send`）。
/// 网络损伤（延迟/丢包）以装饰器形式加在这层之上（`ImpairedTransport`、`FaultInjectingFabric`）。
public final class InMemoryTransport: Transport, @unchecked Sendable {
    public let incoming: AsyncStream<Data>
    private let inContinuation: AsyncStream<Data>.Continuation
    private let peerContinuation: AsyncStream<Data>.Continuation
    /// 对端的地址（写法同真适配器，见 `PeerAddress.normalized`）；不知道为 nil。
    public let peerAddress: String?
    /// 这一对连接是第几条建起来的（两头是同一个号）：`pair` 被调的那一刻取，也就是「连上」的那一刻。
    public let establishedOrder: UInt64?
    /// 对端是「晚收到」的那一头时（`InMemoryLateDelivery`），这一头发的东西和结束先交到这里排着。
    private let late: LateLane?
    private let lock = NSLock()
    private var closedLocally = false

    private init(
        incoming: AsyncStream<Data>,
        inContinuation: AsyncStream<Data>.Continuation,
        peerContinuation: AsyncStream<Data>.Continuation,
        peerAddress: String?,
        establishedOrder: UInt64,
        late: LateLane?
    ) {
        self.incoming = incoming
        self.inContinuation = inContinuation
        self.peerContinuation = peerContinuation
        self.peerAddress = peerAddress
        self.establishedOrder = establishedOrder
        self.late = late
    }

    /// 创建一对相连的端点 (a, b)：a.send -> b.incoming，b.send -> a.incoming。
    ///
    /// - Parameters:
    ///   - aSeesPeerAt: a 这一端报出的对端地址（也就是 b 的地址）。
    ///   - bSeesPeerAt: b 这一端报出的对端地址（也就是 a 的地址）。
    ///   - endpoint: 这条连接连的是哪个端点（`InMemoryFabric.connect` 给）；用例里直接成对的不给，
    ///     `InMemoryLateDelivery` 把它当作 `direct`。
    ///   - late: 要不要让其中一头晚收到（见 `InMemoryLateDelivery`）。a 算连出去的那一头，b 算听的那一头。
    ///     不给就看环境变量——平时没设，和没有这回事一样。
    public static func pair(
        aSeesPeerAt: String? = nil, bSeesPeerAt: String? = nil, endpoint: String? = nil,
        late: InMemoryLateDelivery? = .process
    ) -> (InMemoryTransport, InMemoryTransport) {
        var aCont: AsyncStream<Data>.Continuation!
        let aIn = AsyncStream<Data> { aCont = $0 }
        var bCont: AsyncStream<Data>.Continuation!
        let bIn = AsyncStream<Data> { bCont = $0 }
        let order = TransportOrder.next()
        EndpointList.note(endpoint)
        let slow = late.flatMap { $0.applies(to: endpoint) ? $0 : nil }
        let a = InMemoryTransport(
            incoming: aIn, inContinuation: aCont, peerContinuation: bCont, peerAddress: aSeesPeerAt,
            establishedOrder: order,
            late: slow?.side == .accepted ? LateLane(to: bCont, delay: slow?.delay) : nil)
        let b = InMemoryTransport(
            incoming: bIn, inContinuation: bCont, peerContinuation: aCont, peerAddress: bSeesPeerAt,
            establishedOrder: order,
            late: slow?.side == .dialed ? LateLane(to: aCont, delay: slow?.delay) : nil)
        return (a, b)
    }

    /// 自己这一头关了之后再发：抛 `TransportError.closed`，和真套接字一样（传输契约第 6 条）。上层靠这个错
    /// 知道「连接没了」——不抛的话，「这边先关了、另一个任务还在发」的那个任务永远等不到结局，这种竞态
    /// 仿真里就测不出来。对端关了、自己还没关时发：不抛，数据丢掉（真套接字上这种时候头一两次也发得出去，
    /// 之后才报错；要造「对端没了之后发送报错」用故障注入层）。
    public func send(_ data: Data) async throws {
        // 看一眼状态就放开锁，不在锁里往流里放东西。
        guard !lock.withLock({ closedLocally }) else { throw TransportError.closed }
        if let late { return late.send(data) }
        // 对端若已关闭，yield 为无操作，安全。
        peerContinuation.yield(data)
    }

    public func close() async {
        lock.withLock { closedLocally = true }
        // 结束自己的入站流，并向对端传播 EOF（对端 incoming 结束），模拟 TCP 关闭。
        inContinuation.finish()
        if let late { return late.finish() }
        peerContinuation.finish()
    }
}

/// 让内存连接的一头**晚一点收到**对端发来的东西：数据和结束都晚同样久，先后不变。查用例用的开关，平时不开。
///
/// 内存连接上「发了就到」：对端 `send` 一返回，这一头就读得到。用例很容易借着这一条把「等到了甲」当成
/// 「乙也到了」——甲、乙走的是两条连接，真网络上谁先到没有准。开了它，被点到的那一头（听的 / 连出去的）
/// 在每条连接上都晚 `delay` 才收到，另一头照旧；借了「发了就到」的用例这时就红。和 `CASTLINK_FAST_WAIT`
/// 是一对：那个让用例**看得更早**，这个让对面的东西**到得更晚**。
///
/// **晚的是真实时间**（`Task.sleep`），不看用例的虚拟钟。所以：
/// - 在安静点上拨虚拟钟的那几类用例开了它必然败（数据还在路上，钟已经拨过去了）——那是方法造成的，不是毛病，
///   扫的时候跳过（名单和各自的原因在 `Tools/ci/late-sweep-skip.txt`）。
/// - 一头自己关了之后，还在路上的东西它收不到（和真连接一样）；「关掉自己这头、再把已经到的读出来」这种写法
///   开了它也会败。
///
/// 一次只晚一个方向、最好一次只点一个端点：全部连接一起晚，各条通道之间的先后反而不变，撞不出跨通道的问题。
/// 批量逐端点延迟扫描可运行 `Tools/ci/late-sweep.py`（环境变量说明见下方 `from(environment:)`）。
public struct InMemoryLateDelivery: Sendable, Equatable {
    public enum Side: String, Sendable {
        /// 听的那一头（`listen` 之后接进来的连接）晚收到。
        case accepted
        /// 连出去的那一头（`connect` 拿到的连接）晚收到。
        case dialed
    }

    public var side: Side
    public var delay: TimeSpan
    /// 只管连到这些端点的连接（写法同 `TransportEndpoint.id`；用例里直接 `InMemoryTransport.pair()` 成对的
    /// 那种叫 `direct`）。nil 是全部。
    public var endpoints: Set<String>?

    public init(side: Side = .accepted, delay: TimeSpan, endpoints: Set<String>? = nil) {
        self.side = side
        self.delay = delay
        self.endpoints = endpoints
    }

    func applies(to endpoint: String?) -> Bool {
        guard delay.nanos > 0 else { return false }
        guard let endpoints else { return true }
        return endpoints.contains(endpoint ?? "direct")
    }

    /// 环境变量里要没要：`CASTLINK_LATE_MS`（晚多少毫秒，正整数才算开）、`CASTLINK_LATE_SIDE`（`accepted`
    /// 听的那一头，默认；`dialed` 连出去的那一头）、`CASTLINK_LATE_ENDPOINT`（只管这几个端点，逗号隔开；
    /// 不给是全部）。
    ///
    /// 开了而 `CASTLINK_LATE_SIDE` 写的不是那两个词：当场停下。悄悄按默认的那一头跑完，看着像「扫过了、没红」。
    public static func from(environment: [String: String]) -> InMemoryLateDelivery? {
        guard let text = environment["CASTLINK_LATE_MS"], let millis = Int64(text), millis > 0 else {
            return nil
        }
        var side = Side.accepted
        if let wanted = environment["CASTLINK_LATE_SIDE"], !wanted.isEmpty {
            guard let known = Side(rawValue: wanted) else {
                preconditionFailure("CASTLINK_LATE_SIDE 只能是 accepted 或 dialed，现在是「\(wanted)」")
            }
            side = known
        }
        let endpoints = (environment["CASTLINK_LATE_ENDPOINT"] ?? "")
            .split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return InMemoryLateDelivery(
            side: side, delay: .milliseconds(millis), endpoints: endpoints.isEmpty ? nil : Set(endpoints))
    }

    /// 这个进程的环境变量里要的那一种；没要是 nil。
    public static let process: InMemoryLateDelivery? = from(environment: ProcessInfo.processInfo.environment)
}

/// 一条「晚到」的单行道：交进来的东西照先后、各晚 `delay` 交到对端的入站流，结束也排在后面。
///
/// 搬的那个任务是另起的（只有开了开关才有）：没有人取消它，它跟着这条道走——发的那一头关了（`finish`）或者
/// 被放掉了（没人再拿着这条道），它把排着的交完就结束。
private final class LateLane: Sendable {
    private let queue: AsyncStream<(due: UInt64, data: Data?)>.Continuation
    private let delayNanos: UInt64

    init(to peer: AsyncStream<Data>.Continuation, delay: TimeSpan?) {
        let (waiting, queue) = AsyncStream<(due: UInt64, data: Data?)>.makeStream()
        self.queue = queue
        delayNanos = UInt64(max(delay?.nanos ?? 0, 0))
        Task {
            for await item in waiting {
                let now = DispatchTime.now().uptimeNanoseconds
                if item.due > now { try? await Task.sleep(nanoseconds: item.due - now) }
                guard let data = item.data else { return peer.finish() }
                // 对端若已关闭，yield 为无操作：它自己关了之后，还在路上的东西收不到。
                peer.yield(data)
            }
        }
    }

    func send(_ data: Data) {
        queue.yield((DispatchTime.now().uptimeNanoseconds &+ delayNanos, data))
    }

    func finish() {
        queue.yield((DispatchTime.now().uptimeNanoseconds &+ delayNanos, nil))
        queue.finish()
    }
}

/// 扫端点用的：`CASTLINK_ENDPOINT_LIST=<文件>` 时，每建一条内存连接往那个文件里添一行它连的端点
/// （直接成对的记 `direct`）。`Tools/ci/late-sweep.py` 先这样跑一遍，知道一个测试包里有哪些端点、各连了几回。
enum EndpointList {
    private static let path = ProcessInfo.processInfo.environment["CASTLINK_ENDPOINT_LIST"]

    static func note(_ endpoint: String?) {
        guard let path, !path.isEmpty else { return }
        append(endpoint, to: path)
    }

    /// 往 `path` 里添一行。一次 `write` 添一整行（`O_APPEND`）：几条线程同时添，行与行不会搅在一起。
    static func append(_ endpoint: String?, to path: String) {
        let descriptor = open(path, O_WRONLY | O_APPEND | O_CREAT, 0o644)
        guard descriptor >= 0 else { return }
        defer { close(descriptor) }
        let line = Array("\(endpoint ?? "direct")\n".utf8)
        _ = line.withUnsafeBufferPointer { write(descriptor, $0.baseAddress, $0.count) }
    }
}
