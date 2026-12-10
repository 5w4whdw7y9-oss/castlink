import CastLinkCore
import CastLinkPorts
import EasyConnProtocol
import Foundation

// 没有浏览到车机时，用户点一下「扫描整个网段」找一遍（`EasyConnReverseSink.scanForReceivers()`）。
//
// 车机不广播自己（或者广播被这个网络挡了）的时候，服务浏览一台也找不到，用户只能手填地址。这时对几个
// 「车机多半在的地址」各试一下它等邀请的端口：只建连接、一个字节不发、连上就关。连得上的报成一台接收端
// （来源标 `.probed`），连它的时候照常走完整的邀请，对方不是车机就在那一步分出来。
//
// **不自己找**：每一遍都是用户点了才探，探一遍整个局域网网段就完（`ReceiverScanReach.wholeNetwork`）：
// - 先排以前连成功过且仍在本机网段内的地址与各网段车机多半在的地址，再逐一排手机所在的每个局域网网段里的
//   其余地址（比 /24 大的网段只算手机自己所在的那个 /24），一共至多 254 个；
// - 16 个一批、一批至多等 1 秒，一批完了才起下一批——任何时刻挂着的连接不超过 16 条；254 个地址至多 16 批、16 秒。
//
// 不因为探测到了就发邀请：邀请会把车机上的应用拉到前台。只建连接不发字节，车机上没有任何动静
// （真接收端实测）。

/// 该去探哪些地址（纯函数）。
enum EasyConnProbeCandidates {
    /// 「多半在的那几个」一遍最多探这么多个；也是一批的大小：同一时刻挂着的连接不超过这么多条。
    static let limit = 16
    /// 「整个网段」一遍最多探这么多个（一个 /24 里能分给主机的地址数）。
    static let wholeNetworkLimit = 254

    /// - Parameters:
    ///   - local: 本机地址表。
    ///   - remembered: 以前连成功过的端点（`地址:端口`），最近的在前。
    ///   - invitePort: 车机等邀请的端口。
    /// - Returns: 要探的端点（`地址:端口`），按先后，不重复。先是以前连成功过、现在还在本机某个网段里的；
    ///   再是各网段里车机多半在的地址（见 `Subnet.likelyCarHosts`）。不扫整个网段。
    static func endpoints(local: [LocalAddress], remembered: [String], invitePort: Int) -> [String] {
        let subnets = local.compactMap(Subnet.init)
        var result: [String] = []
        func add(_ endpoint: String) {
            if result.count < limit, !result.contains(endpoint) { result.append(endpoint) }
        }
        // 换了网络，记着的那个地址就是别人的了：不在本机现在的网段里的不试。本机自己的地址也不试。
        for endpoint in remembered {
            guard let host = EasyConnReverseSink.ipv4Host(of: endpoint),
                let octets = EasyConnReverseSink.ipv4Octets(host)
            else { continue }
            let address = Subnet.value(octets)
            if subnets.contains(where: { $0.contains(address) && $0.own != address }) { add(endpoint) }
        }
        for subnet in subnets {
            for host in subnet.likelyCarHosts { add("\(Subnet.text(host)):\(invitePort)") }
        }
        return result
    }

    /// 找整个网段时要探的端点，按先后，不重复，至多 `wholeNetworkLimit` 个：先是 `endpoints` 给的那几个（车机
    /// 多半在的），再是各个局域网网段里其余的每一个地址（`Subnet.neighbours`，从小到大）。只有局域网网卡上、
    /// 私有地址段的网段（`Subnet.init`）：蜂窝、公网地址一个都不探。
    static func wholeNetwork(local: [LocalAddress], remembered: [String], invitePort: Int) -> [String] {
        var result = endpoints(local: local, remembered: remembered, invitePort: invitePort)
        var seen = Set(result)
        for subnet in local.compactMap(Subnet.init) {
            for host in subnet.neighbours where result.count < wholeNetworkLimit {
                let endpoint = "\(Subnet.text(host)):\(invitePort)"
                if seen.insert(endpoint).inserted { result.append(endpoint) }
            }
        }
        return Array(result.prefix(wholeNetworkLimit))
    }

    /// 本机所在的一个局域网网段。
    struct Subnet {
        /// 本机在这个网段上的地址。
        let own: UInt32
        let network: UInt32
        /// 网段里能分给主机的地址数（去掉网络地址和广播地址）。
        let hostCount: UInt32

        /// 只认局域网网卡上、私有地址段、前缀长度 16–30 的：蜂窝那块网卡（点对点，前缀 32；或运营商的大网段，
        /// 运营商也会分 `10.x`，所以还要看网卡是不是局域网）不是局域网，往它的「第一个地址」发连接是在打扰运营商的设备。
        init?(_ address: LocalAddress) {
            guard address.kind == .lan, (16...30).contains(address.prefixLength),
                let octets = EasyConnReverseSink.ipv4Octets(address.address), Self.isPrivate(octets)
            else { return nil }
            let mask = UInt32.max << UInt32(32 - address.prefixLength)
            own = Self.value(octets)
            network = own & mask
            hostCount = ~mask - 1
        }

        func contains(_ address: UInt32) -> Bool { address > network && address <= network + hostCount }

        /// 这个网段里车机多半在的地址。
        ///
        /// - 手机连着车机的热点：车机通常是网段的第一个地址（如热点网关 `192.168.43.1`）。
        /// - 手机自己开着热点（本机就是第一个地址）：车机是连进来的某一台。网段小（至多 14 台，苹果的
        ///   个人热点是 `172.20.10.1/28`）才逐个试，大的不试。
        var likelyCarHosts: [UInt32] {
            let first = network + 1
            if own != first { return [first] }
            guard hostCount >= 2, hostCount <= 14 else { return [] }
            return (2...hostCount).map { network + $0 }
        }

        /// 找整个网段时这个网段里要探的地址（从小到大，不含本机）：网段不比 /24 大的，是每一个能分给主机的
        /// 地址；比 /24 大的只算本机自己所在的那个 /24——整个 /16 有六万多个地址，不扫。
        var neighbours: [UInt32] {
            var low = network + 1
            var high = network + hostCount
            if hostCount > 254 {
                let base = own & 0xFFFF_FF00
                low = max(low, base + 1)
                high = min(high, base + 254)
            }
            guard low <= high else { return [] }
            return (low...high).filter { $0 != own }
        }

        static func value(_ octets: [UInt8]) -> UInt32 { octets.reduce(0) { $0 << 8 | UInt32($1) } }

        static func text(_ value: UInt32) -> String {
            [24, 16, 8, 0].map { String((value >> UInt32($0)) & 0xFF) }.joined(separator: ".")
        }

        private static func isPrivate(_ octets: [UInt8]) -> Bool {
            octets[0] == 10 || (octets[0] == 172 && (16...31).contains(octets[1]))
                || (octets[0] == 192 && octets[1] == 168)
        }
    }
}

/// 浏览到的和探测到的接收端合成一份对外的事件（纯状态机，无 I/O）。
///
/// 规矩：有浏览到的车机时不探测，探测到的那几台也不留——同一个端点的让位给浏览到的（报 `updated`，
/// 来源、名字、身份都换成浏览到的），其余的撤掉（没人再盯着它们在不在）。浏览到的都下线了，又可以应要求探。
struct ProbeLedger {
    /// 探测到的接收端连着这么多轮连不上，报它下线。
    static let missesBeforeGone = 2

    private let sinkID: SinkID
    private var announced: Set<String> = []
    /// 探测到的：端点 → 已经连着几轮没连上。
    private var probed: [String: Int] = [:]

    init(sinkID: SinkID) { self.sinkID = sinkID }

    /// 一台浏览到的都没有：该探测。
    var nothingAnnounced: Bool { announced.isEmpty }

    /// 浏览那一头来了一个事件，返回要对外报的。
    mutating func announced(_ event: PeerEvent) -> [PeerEvent] {
        switch event {
        case .appeared(let peer), .updated(let peer):
            let known = announced.contains(peer.id) || probed[peer.id] != nil
            announced.insert(peer.id)
            probed[peer.id] = nil
            var events: [PeerEvent] = [known ? .updated(peer) : .appeared(peer)]
            for id in probed.keys.sorted() { events.append(.disappeared(id: id)) }
            probed.removeAll()
            return events
        case .disappeared(let id):
            guard announced.remove(id) != nil else { return [] }
            return [.disappeared(id: id)]
        }
    }

    /// 一轮探测里有一个端点连上了（不等这一轮探完就报）。头一回连上的报上线；已经报过的只是把
    /// 「连着几轮没连上」清零。浏览到了车机之后来的不算。
    mutating func reached(_ endpoint: String) -> [PeerEvent] {
        guard announced.isEmpty else { return [] }
        let known = probed[endpoint] != nil
        probed[endpoint] = 0
        return known ? [] : [.appeared(peer(at: endpoint))]
    }

    /// 一轮探完了：这一轮探了、没连上的、以前探测到的接收端各记一次，连着 `missesBeforeGone` 轮就报下线
    /// （按端点排序）。这一轮没探到的不记（范围小的那一遍不探整个网段里找到的那一台，不能当它没了）。
    /// 浏览到了车机之后来的不算。
    mutating func roundFinished(tried: Set<String>, reachable: Set<String>) -> [PeerEvent] {
        guard announced.isEmpty else { return [] }
        var events: [PeerEvent] = []
        for id in probed.keys.sorted() where tried.contains(id) && !reachable.contains(id) {
            let misses = (probed[id] ?? 0) + 1
            if misses >= Self.missesBeforeGone {
                probed[id] = nil
                events.append(.disappeared(id: id))
            } else {
                probed[id] = misses
            }
        }
        return events
    }

    /// 换了网络：探测到的那几台是上一个网络里的，都撤掉（按端点排序）。
    mutating func forgetProbed() -> [PeerEvent] {
        defer { probed.removeAll() }
        return probed.keys.sorted().map { .disappeared(id: $0) }
    }

    /// 探测到的接收端长什么样：没有名字和身份可报，名字里带上地址，来源标成探测到的。
    func peer(at endpoint: String) -> DiscoveredPeer {
        let host = EasyConnReverseSink.ipv4Host(of: endpoint) ?? endpoint
        return DiscoveredPeer(id: endpoint, name: "车机（\(host)）", sinkID: sinkID, origin: .probed)
    }
}

/// 连成功过的车机端点，跨启动记着（最近的在前，至多 3 个），存在组合根给的键值存储里。
///
/// 探测时排在前头试（`EasyConnProbeCandidates`）：不在本机现在的网段里的不试，所以换了网络它不会去打扰
/// 别人的设备。记的只是局域网里的一个 `地址:端口`，不是凭据。只记 IPv4 的端点——探测只认这种。
///
/// 读写不加锁：两条会话前后脚连成、丢掉其中一次更新没有害处。
public struct EasyConnEndpointMemory: Sendable {
    public static let key = "easyconn.connectedEndpoints.v1"
    public static let capacity = 3

    private let store: any KeyValueStore

    public init(store: any KeyValueStore) {
        self.store = store
    }

    /// 记着的端点，最近的在前。存的东西读不懂（不是一张字符串表）就当没有；里面不是 IPv4 端点的不要。
    public var all: [String] {
        guard let data = store.data(forKey: Self.key),
            let list = try? JSONDecoder().decode([String].self, from: data)
        else { return [] }
        return Array(list.filter(Self.isUsable).prefix(Self.capacity))
    }

    /// 连成了一次：排到最前面。不是 IPv4 端点的不记。
    public func note(_ endpoint: String) {
        guard Self.isUsable(endpoint) else { return }
        let list = [endpoint] + all.filter { $0 != endpoint }
        store.set(try? JSONEncoder().encode(Array(list.prefix(Self.capacity))), forKey: Self.key)
    }

    private static func isUsable(_ endpoint: String) -> Bool {
        guard let host = EasyConnReverseSink.ipv4Host(of: endpoint) else { return false }
        return EasyConnReverseSink.ipv4Octets(host) != nil
    }
}

/// 进程里记着的、最近连成功过的端点（最近的在前，至多 3 个）。跨启动的那一份是 `EasyConnEndpointMemory`
/// （组合根给了存储才有），或者组合根自己给的 `rememberedAddresses`。
final class RecentEndpoints: @unchecked Sendable {
    private let lock = NSLock()
    private var endpoints: [String] = []

    func note(_ endpoint: String) {
        lock.withLock {
            endpoints.removeAll { $0 == endpoint }
            endpoints.insert(endpoint, at: 0)
            if endpoints.count > 3 { endpoints.removeLast() }
        }
    }

    var all: [String] { lock.withLock { endpoints } }
}

/// 这个宿此刻有没有正在连、或者连着的会话。有的时候不探测：对正在投屏的车机再建连接会怎样没有实测。
final class ConnectActivity: @unchecked Sendable {
    private let lock = NSLock()
    /// 记号 → 连的是哪个端点、握手走完了没有。
    private var live: [Int: (endpoint: String, established: Bool)] = [:]
    private var nextToken = 0

    /// 对 `endpoint` 的一次连接开始。返回的记号在连接失败、或连成的会话收尾时交还（多还几次无妨）。
    func begin(_ endpoint: String) -> Int {
        lock.withLock {
            nextToken += 1
            live[nextToken] = (endpoint, false)
            return nextToken
        }
    }

    /// 这次连接的握手走完了，会话连着。
    func established(_ token: Int) { lock.withLock { live[token]?.established = true } }

    func end(_ token: Int) { lock.withLock { live[token] = nil } }

    var isBusy: Bool { lock.withLock { !live.isEmpty } }

    /// 此刻连着会话的端点（握手走完、还没收尾），按端点排序。正在握手的不算：还不知道连不连得上。
    var establishedEndpoints: [String] {
        lock.withLock { Set(live.values.filter(\.established).map(\.endpoint)).sorted() }
    }
}

/// 一个「找一遍」的请求：第几号、找多大的范围、找整个网段时进度报给谁。
struct ScanRequest: Sendable {
    let id: Int
    let reach: ReceiverScanReach
    let progress: @Sendable (ReceiverScanProgress) -> Void
}

/// 「找一遍」的请求从外面递到正开着的那条发现流里（`Prober`），答复从那里回来。
///
/// 每个请求只答一次：答复存在这里，谁先答（找完了、不要了、发现流停了）谁从表里拿走它。没有发现流开着的时候
/// 递不进去（`ask` 返回 nil），由叫的那一头自己答「没在找」。
final class ScanDesk: @unchecked Sendable {
    private let lock = NSLock()
    private var lastID = 0
    private var lastSeat = 0
    /// 正开着的那条发现流：来了请求、请求不要了，各叫它一声。新开的一条顶掉旧的。
    private var seat: (number: Int, asked: @Sendable (ScanRequest) -> Void, dropped: @Sendable (Int) -> Void)?
    /// 还没答的请求：号 → 递给了哪一条发现流、怎么答。
    private var waiting: [Int: (seat: Int, reply: @Sendable (ReceiverScanOutcome) -> Void)] = [:]

    /// 此刻有没有发现流接着请求（用例看的）。
    var isAttached: Bool { lock.withLock { seat != nil } }

    /// 一条发现流开了：以后的请求递给它。返回它的座号，停的时候拿来 `detach`。
    func attach(
        asked: @escaping @Sendable (ScanRequest) -> Void, dropped: @escaping @Sendable (Int) -> Void
    ) -> Int {
        lock.withLock {
            lastSeat += 1
            seat = (lastSeat, asked, dropped)
            return lastSeat
        }
    }

    /// 那条发现流停了：递给它、还没答的请求都答「不要了」；它还是当前那一条的话，以后的请求没处递。
    func detach(_ number: Int) {
        let orphans = lock.withLock { () -> [@Sendable (ReceiverScanOutcome) -> Void] in
            if seat?.number == number { seat = nil }
            let mine = waiting.filter { $0.value.seat == number }
            for id in mine.keys { waiting[id] = nil }
            return mine.values.map(\.reply)
        }
        for reply in orphans { reply(ReceiverScanOutcome(notScanned: .cancelled)) }
    }

    /// 递一个请求。返回它的号；没有发现流开着为 nil（`reply` 不会被叫）。
    func ask(
        _ reach: ReceiverScanReach, progress: @escaping @Sendable (ReceiverScanProgress) -> Void,
        reply: @escaping @Sendable (ReceiverScanOutcome) -> Void
    ) -> Int? {
        let placed = lock.withLock { () -> (id: Int, asked: @Sendable (ScanRequest) -> Void)? in
            guard let seat else { return nil }
            lastID += 1
            waiting[lastID] = (seat.number, reply)
            return (lastID, seat.asked)
        }
        guard let placed else { return nil }
        placed.asked(ScanRequest(id: placed.id, reach: reach, progress: progress))
        return placed.id
    }

    /// 答那一号请求。已经答过的不再答。
    func answer(_ id: Int, _ outcome: ReceiverScanOutcome) {
        let reply = lock.withLock { waiting.removeValue(forKey: id)?.reply }
        reply?(outcome)
    }

    /// 那一号请求不要了：当场答「不要了」，并告诉正办着它的那条发现流。
    func drop(_ id: Int) {
        let (reply, dropped) = lock.withLock {
            () -> ((@Sendable (ReceiverScanOutcome) -> Void)?, (@Sendable (Int) -> Void)?) in
            guard let entry = waiting.removeValue(forKey: id) else { return (nil, nil) }
            return (entry.reply, seat?.number == entry.seat ? seat?.dropped : nil)
        }
        reply?(ReceiverScanOutcome(notScanned: .cancelled))
        dropped?(id)
    }
}

/// 一次 `scanForReceivers()` 的号：叫它的任务被取消时凭它去撤。号还没拿到就被取消的，拿到的那一下撤。
private final class ScanTicket: @unchecked Sendable {
    private let lock = NSLock()
    private var id: Int?
    private var cancelled = false

    /// 拿到号了。返回这时是不是已经被取消。
    func issued(_ id: Int) -> Bool {
        lock.withLock {
            self.id = id
            return cancelled
        }
    }

    /// 被取消了。返回要撤的号（还没拿到为 nil）。
    func cancel() -> Int? {
        lock.withLock {
            cancelled = true
            return id
        }
    }
}

extension EasyConnReverseSink: ReceiverScanning {
    /// 一轮探测里等连接结果的时限：到点还没连上的统一取消。车机在同一个局域网里，连得上的几十毫秒就有结果。
    static let probeTimeout = TimeSpan.seconds(1)

    /// 用户点了「扫描整个网段」：对手机所在整个局域网网段里的地址各试一下车机等邀请的口，连得上的从持续发现的那条流
    /// 里报出来（来源 `.probed`）。只找这一遍（`EasyConnProbeCandidates.wholeNetwork`，先试记着的与多半在的地址，
    /// 至多 254 个，16 个一批）。
    ///
    /// 没有发现流开着（没在找车机）答 `.notSearching`；已经浏览到车机了答 `.alreadyFound`；这个宿正在连、连着
    /// 答 `.busy`（对正在投屏的车机再建连接会怎样没有实测）。正找着又有人叫：等同一遍的结果并立即收到当前进度。
    public func scanForReceivers(
        _ reach: ReceiverScanReach, progress: @escaping @Sendable (ReceiverScanProgress) -> Void
    ) async -> ReceiverScanOutcome {
        let ticket = ScanTicket()
        let desk = scanDesk
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<ReceiverScanOutcome, Never>) in
                let reply: @Sendable (ReceiverScanOutcome) -> Void = { continuation.resume(returning: $0) }
                guard let id = desk.ask(reach, progress: progress, reply: reply) else {
                    return continuation.resume(returning: ReceiverScanOutcome(notScanned: .notSearching))
                }
                if ticket.issued(id) { desk.drop(id) }
            }
        } onCancel: {
            if let id = ticket.cancel() { desk.drop(id) }
        }
    }

    /// 持续发现，另应要求找一遍（`scanForReceivers()`）。
    func peerEvents(
        scanningAlongside announced: AsyncThrowingStream<PeerEvent, any Error>,
        addresses: any LocalAddressProvider, env: RuntimeEnv
    ) -> AsyncThrowingStream<PeerEvent, any Error> {
        let prober = Prober(sink: self, addresses: addresses, env: env)
        let desk = scanDesk
        return AsyncThrowingStream { continuation in
            // 请求递得进来的那个座位在这条流建出来的当场就占上，不等下面的任务排上队：流刚开、用户紧跟着点
            // 「扫描整个网段」的，不至于落个「没在找」。
            let (inbox, post) = AsyncStream<ProberInput>.makeStream()
            let seat = desk.attach(
                asked: { post.yield(.scanAsked($0)) }, dropped: { post.yield(.scanDropped($0)) })
            let driver = Task {
                await prober.run(
                    announced: announced, inbox: inbox, post: post, seat: seat, into: continuation)
            }
            continuation.onTermination = { _ in driver.cancel() }
        }
    }

    /// 探一个端点时依次用哪几种路由：和发邀请用的一样（见 `pinsInviteToPeerSubnet`）。
    func probeRoutes(to endpoint: String) -> [RouteHint] {
        guard pinsInviteToPeerSubnet, let host = Self.ipv4Host(of: endpoint) else { return [route] }
        return [.matchingSubnet(host), route]
    }

    /// 这些端点里现在连得上的。各自只建连接、不发字节、连上就关；一起发起，到点还没有结果的统一取消。
    /// 只有连上了才算数：被拒绝、连不通、到点没结果都不算（有的系统对不存在的地址也立刻报「被拒绝」）。
    /// - Parameter onReached: 每连上一个就叫一次，不等别的有结果。
    static func reachable(
        among candidates: [(endpoint: String, routes: [RouteHint])], within limit: TimeSpan,
        fabric: any TransportFabric, clock: any TimeSource, onReached: @Sendable (String) -> Void
    ) async -> Set<String> {
        await withTaskGroup(of: ProbeOutcome.self) { group in
            for candidate in candidates {
                group.addTask {
                    // 钉着网卡的那次当场失败就换下一种路由；被取消（到点了）就不再试。
                    for route in candidate.routes where !Task.isCancelled {
                        let endpoint = TransportEndpoint(candidate.endpoint)
                        if let transport = try? await fabric.connect(to: endpoint, route: route) {
                            await transport.close()
                            return .up(candidate.endpoint)
                        }
                    }
                    return .down
                }
            }
            group.addTask {
                await clock.sleep(for: limit)
                return .deadline
            }
            var up: Set<String> = []
            var pending = candidates.count
            while pending > 0, let outcome = await group.next() {
                switch outcome {
                case .up(let endpoint):
                    up.insert(endpoint)
                    pending -= 1
                    onReached(endpoint)
                case .down:
                    pending -= 1
                case .deadline:
                    // 到点：还没结果的取消，等它们收场。取消的那一刻恰好连上的照样算连上（它已经被关掉了）。
                    group.cancelAll()
                }
            }
            group.cancelAll()
            return up
        }
    }
}

private enum ProbeOutcome: Sendable {
    case up(String)
    case down
    case deadline
}

/// 一条持续发现的流对应一个：把浏览到的原样报出去，另应要求探一遍。流停了它就停，时钟上不留定时器。
///
/// 浏览的事件、有人叫找一遍、一遍探完了、网络变了，都排进同一个队列，由一个循环按先后处理——状态只有
/// 这个循环碰，不用锁。**没人叫的时候它不碰网络**：只是把浏览到的转出去。
private enum ProberInput: Sendable {
    case announced(PeerEvent)
    case browsingEnded((any Error)?)
    case networkChanged
    /// 有人叫找一遍（`ScanDesk` 递来的请求）。
    case scanAsked(ScanRequest)
    /// 那一号请求不要了。
    case scanDropped(Int)
    /// 正在探的这一遍里有一个端点连上了。带着起它的时候是第几代，过期的不理。
    case reached(generation: Int, endpoint: String)
    /// 正在探的这一遍又探完了一批：到这里一共探了几个、连得上几个。
    case batchFinished(generation: Int, tried: Int, found: Int)
    case roundFinished(generation: Int, tried: [String], reachable: Set<String>)
}

private struct Prober: Sendable {
    let sink: EasyConnReverseSink
    let addresses: any LocalAddressProvider
    let env: RuntimeEnv

    /// - Parameters:
    ///   - inbox / post: 这个循环的队列和往里放东西的那一头（`ScanDesk` 的请求也从 `post` 进来）。
    ///   - seat: 在 `ScanDesk` 占的座号，停的时候交还。
    func run(
        announced: AsyncThrowingStream<PeerEvent, any Error>,
        inbox: AsyncStream<ProberInput>, post: AsyncStream<ProberInput>.Continuation, seat: Int,
        into continuation: AsyncThrowingStream<PeerEvent, any Error>.Continuation
    ) async {
        let browsing = Task {
            do {
                for try await event in announced { post.yield(.announced(event)) }
                post.yield(.browsingEnded(nil))
            } catch {
                post.yield(.browsingEnded(error))
            }
        }
        // 网络通断有变化时看一眼本机地址表：变了，找到的那几台就不是这个网络里的了。
        let watching = env.connectivity.map { monitor in
            Task {
                for await _ in monitor.events { post.yield(.networkChanged) }
            }
        }
        let desk = sink.scanDesk
        var round: Task<Void, Never>?
        defer {
            browsing.cancel()
            watching?.cancel()
            round?.cancel()
            // 递给这一条流、还没答的请求都答「不要了」。
            desk.detach(seat)
        }

        var ledger = ProbeLedger(sinkID: sink.id)
        // 每起一遍、每作废一遍加一：作废的那一遍迟到的结果不理。
        var generation = 0
        // 等着正在探的这一遍的请求；这一遍的范围、一共要探几个、最近报过的进度。
        var asking: [ScanRequest] = []
        var reach = ReceiverScanReach.wholeNetwork
        var progress = ReceiverScanProgress(tried: 0, total: 0, found: 0)
        var reachedNow: Set<String> = []
        var local = addresses.currentAddresses()
        let (clock, fabric) = (env.clock, env.fabric)

        func abandonRound(answering reason: ReceiverScanOutcome.NotScanned) {
            generation += 1
            round?.cancel()
            round = nil
            // 没探完的那一遍不记 `easyconn.probe.round`；探到第几个、连得上几个带在答复里，叫的那一头自己记。
            for request in asking {
                desk.answer(
                    request.id,
                    ReceiverScanOutcome(tried: progress.tried, found: progress.found, notScanned: reason))
            }
            asking.removeAll()
        }

        func remembered() -> [String] {
            sink.recentEndpoints.all + (sink.endpointMemory?.all ?? []) + sink.rememberedAddresses()
        }

        /// 本机地址表和上一回看的不一样了：探测到的那几台是上一个网络里的，撤掉。
        func noticeTheNetwork() -> Bool {
            let now = addresses.currentAddresses()
            guard now != local else { return false }
            local = now
            for translated in ledger.forgetProbed() { continuation.yield(translated) }
            return true
        }

        for await input in inbox {
            switch input {
            case .announced(let event):
                for translated in ledger.announced(event) { continuation.yield(translated) }
                // 浏览到车机了：正探着的停下，用不着了。
                if !ledger.nothingAnnounced, round != nil { abandonRound(answering: .alreadyFound) }

            case .browsingEnded(let error):
                // 浏览停了（没有本地网络权限、或别的原因），这条流也跟着结束，和不探测时一样。
                continuation.finish(throwing: error)
                return

            case .networkChanged:
                if noticeTheNetwork(), round != nil { abandonRound(answering: .cancelled) }

            case .scanAsked(let request):
                // 正探着：范围一样的等同一遍的结果，不另起一遍，并立即报当前进度；范围不一样的不接（一次只探一遍）。
                if round != nil {
                    guard request.reach == reach else {
                        desk.answer(request.id, ReceiverScanOutcome(notScanned: .busy))
                        continue
                    }
                    asking.append(request)
                    request.progress(progress)
                    continue
                }
                guard ledger.nothingAnnounced else {
                    desk.answer(request.id, ReceiverScanOutcome(notScanned: .alreadyFound))
                    continue
                }
                // 这个宿正在连、或者连着：不去碰别的地址。
                guard !sink.activity.isBusy else {
                    desk.answer(request.id, ReceiverScanOutcome(notScanned: .busy))
                    continue
                }
                _ = noticeTheNetwork()
                let port = EasyConnDiscovery.defaultInvitePort
                let candidates =
                    request.reach == .likely
                    ? EasyConnProbeCandidates.endpoints(
                        local: local, remembered: remembered(), invitePort: port)
                    : EasyConnProbeCandidates.wholeNetwork(
                        local: local, remembered: remembered(), invitePort: port)
                let targets = candidates.map { (endpoint: $0, routes: sink.probeRoutes(to: $0)) }
                generation += 1
                let current = generation
                asking = [request]
                reach = request.reach
                progress = ReceiverScanProgress(tried: 0, total: candidates.count, found: 0)
                reachedNow = []
                request.progress(progress)
                round = Task {
                    // 一批一批来：一批里的一起试，都有了结果（至多等 `probeTimeout`）才起下一批。
                    var reachable: Set<String> = []
                    var done = 0
                    while done < targets.count, !Task.isCancelled {
                        let batch = Array(targets[done...].prefix(EasyConnProbeCandidates.limit))
                        let up = await EasyConnReverseSink.reachable(
                            among: batch, within: EasyConnReverseSink.probeTimeout, fabric: fabric,
                            clock: clock
                        ) { post.yield(.reached(generation: current, endpoint: $0)) }
                        if Task.isCancelled { return }
                        reachable.formUnion(up)
                        done += batch.count
                        post.yield(.batchFinished(generation: current, tried: done, found: reachable.count))
                    }
                    if !Task.isCancelled {
                        post.yield(
                            .roundFinished(generation: current, tried: candidates, reachable: reachable))
                    }
                }

            case .scanDropped(let id):
                asking.removeAll { $0.id == id }
                // 等着这一遍的都不要了：停下。
                if asking.isEmpty, round != nil { abandonRound(answering: .cancelled) }

            case .reached(let found, let endpoint):
                guard found == generation else { continue }
                for translated in ledger.reached(endpoint) { continuation.yield(translated) }
                // 连上一个就把「连得上几个」报上去，不等这一批完。
                if round != nil, reachedNow.insert(endpoint).inserted {
                    progress.found = reachedNow.count
                    for request in asking { request.progress(progress) }
                }

            case .batchFinished(let batch, let tried, let found):
                guard batch == generation, round != nil else { continue }
                progress.tried = tried
                progress.found = max(progress.found, found)
                for request in asking { request.progress(progress) }

            case .roundFinished(let finished, let tried, let reachable):
                guard finished == generation else { continue }
                round = nil
                for translated in ledger.roundFinished(tried: Set(tried), reachable: reachable) {
                    continuation.yield(translated)
                }
                // 每找一遍记一笔。蜂窝、VPN 只记类别和网卡名，不记地址。整个网段的那一遍不把两百多个地址
                // 逐个列出来：探的就是 `local` 里那几个局域网网段；只试多半在的那几个的把试了哪几个列出来。
                env.note(
                    "easyconn.probe.round",
                    [
                        "reach": reach.rawValue,
                        "local": local.map {
                            $0.addressMayBeWritten ? "\($0.address)/\($0.prefixLength)" : $0.categoryText
                        }
                        .joined(separator: ","),
                        "candidates": "\(tried.count)",
                        "tried": reach == .likely ? tried.joined(separator: ",") : "",
                        "reachable": reachable.sorted().joined(separator: ","),
                    ])
                let outcome = ReceiverScanOutcome(tried: tried.count, found: reachable.count)
                for request in asking { desk.answer(request.id, outcome) }
                asking.removeAll()
            }
        }
    }
}
