import CastLinkPorts
import Foundation

/// 内存传输 fabric：支持在端点监听、以及连接到监听中的端点，双向。
/// 亿连是「车机反向连手机」，所以两端都要能 listen + connect。
public final class InMemoryFabric: TransportFabric, @unchecked Sendable {
    private let lock = NSLock()
    /// 每个端点当前的监听口。`serial` 用来认出是哪一次 `listen`：同一端点关了再开之后，
    /// 旧监听口再被关一次不能动到新的那个。
    private var listeners: [String: (serial: UInt64, backlog: AcceptBacklog)] = [:]
    private var nextListenerSerial: UInt64 = 0
    private var impairments: [String: NetworkImpairment] = [:]
    private var interfaces: [String: (kind: InterfaceKind, address: String?)] = [:]
    private var handOverHook: (@Sendable () async -> Void)?
    private let clock: any TimeSource
    private let lateDelivery: InMemoryLateDelivery?

    /// - Parameter lateDelivery: 这张网络上的连接要不要让一头晚收到（见 `InMemoryLateDelivery`）。不给就看
    ///   环境变量——平时没设，和没有这回事一样。
    public init(clock: any TimeSource = VirtualClock(), lateDelivery: InMemoryLateDelivery? = .process) {
        self.clock = clock
        self.lateDelivery = lateDelivery
    }

    /// 给某端点设置损伤：连接到它的「客户端出站」会被施加。
    public func setImpairment(_ impairment: NetworkImpairment, for endpoint: TransportEndpoint) {
        lock.lock()
        impairments[endpoint.id] = impairment
        lock.unlock()
    }

    /// 登记某端点可达的网卡类型与本地地址，供 `RouteHint` 匹配（未登记的端点只接受 `.any`）。
    public func setInterface(
        _ kind: InterfaceKind, address: String? = nil, for endpoint: TransportEndpoint
    ) {
        lock.lock()
        interfaces[endpoint.id] = (kind, address)
        lock.unlock()
    }

    /// 便捷：在端点监听并对每个入站连接调用 handler（相当于一个服务端）。
    public func serve(
        _ endpoint: TransportEndpoint,
        impairment: NetworkImpairment = .perfect,
        _ handler: @escaping @Sendable (any Transport) -> Void
    ) {
        if impairment.isActive { setImpairment(impairment, for: endpoint) }
        guard let listener = try? listen(on: endpoint) else { return }
        Task {
            for await transport in listener.connections { handler(transport) }
        }
    }

    public func listen(on endpoint: TransportEndpoint) throws -> any TransportListener {
        let backlog = AcceptBacklog()
        lock.lock()
        // 端口写 0 = 让系统挑一个（和真的网络一样）：从 49152 起找这个主机上第一个没人听的。
        var endpoint = endpoint
        if let host = Self.hostAskingForAnyPort(endpoint) {
            var candidate = 49152
            while listeners["\(host):\(candidate)"] != nil, candidate < 65535 { candidate += 1 }
            endpoint = TransportEndpoint("\(host):\(candidate)")
        }
        // 端点已被监听 = 真机的 EADDRINUSE。原先静默覆盖会掩盖「监听器泄漏」这类 bug
        // （上一次会话没关监听器、重连又 listen 同端口）——现在抛错，让仿真也能抓到。
        guard listeners[endpoint.id] == nil else {
            lock.unlock()
            throw TransportError.addressInUse
        }
        nextListenerSerial += 1
        let serial = nextListenerSerial
        listeners[endpoint.id] = (serial, backlog)
        lock.unlock()
        let id = endpoint.id
        return InMemoryListener(
            endpoint: endpoint, connections: AsyncStream(unfolding: { await backlog.next() })
        ) { [weak self] in
            self?.removeListener(id, serial: serial)
            return backlog.close() ?? []
        }
    }

    /// 端点写的是「主机:0」时给出主机；别的（没有端口、端口不是 0）是 nil。
    private static func hostAskingForAnyPort(_ endpoint: TransportEndpoint) -> String? {
        guard let colon = endpoint.id.lastIndex(of: ":"),
            endpoint.id[endpoint.id.index(after: colon)...] == "0"
        else { return nil }
        return String(endpoint.id[..<colon])
    }

    private func lookup(
        _ id: String
    ) -> (
        listener: (serial: UInt64, backlog: AcceptBacklog)?,
        impairment: NetworkImpairment, hook: (@Sendable () async -> Void)?
    ) {
        lock.lock()
        defer { lock.unlock() }
        return (listeners[id], impairments[id] ?? .perfect, handOverHook)
    }

    /// 给用例用的缝：`connect` 查到监听口之后、把连接交过去之前叫一声。用例在这一下关监听口，就站在了
    /// 「查到了、还没交过去」那个空当里（平时只有机器很忙才撞得到）。给 nil 是不要了。
    func beforeHandOver(_ hook: (@Sendable () async -> Void)?) {
        lock.lock()
        handOverHook = hook
        lock.unlock()
    }

    public func connect(to endpoint: TransportEndpoint) async throws -> any Transport {
        try await connect(to: endpoint, from: nil)
    }

    /// 连到一个端点，并说明这条连接是从哪个地址发起的：监听的那一端拿到的连接会把它报成对端地址
    /// （`Transport.peerAddress`）。不说明的话那一端报 nil（不知道）——真适配器在拿不到来源地址时也是这样。
    /// 发起的这一端报的对端地址总是端点的主机部分。
    public func connect(to endpoint: TransportEndpoint, from source: String?) async throws -> any Transport {
        let (listener, impairment, hook) = lookup(endpoint.id)
        guard let listener else { throw TransportError.refused }
        let (client, server) = InMemoryTransport.pair(
            aSeesPeerAt: Self.host(of: endpoint), bSeesPeerAt: source.map(PeerAddress.normalized),
            endpoint: endpoint.id, late: lateDelivery)
        await hook?()
        // 查到监听口之后、把连接交过去之前，监听口关了：交不进去。原先照样把这一头交给调用方——没人接、也没人关，
        // 调用方等「对面关连接」会一直等下去。真机上这一下是「连接被拒」。
        // 监听口还开着而没人来取（读连接流的任务被取消了，或者监听口对象没人留着）是另一回事——相当于真机上
        // 听着却没人 accept：连得上，没人理，连接排在监听口那里，监听口关的时候由它关掉。
        guard listener.backlog.offer(server) else { throw TransportError.refused }
        if impairment.isActive {
            return ImpairedTransport(client, impairment: impairment, clock: clock)
        }
        return client
    }

    /// 这张内存网络上地址为 `address` 的一台主机：从它发起的连接都带着这个来源地址，其余和直接用
    /// 这张网络一样（监听、路由约束照旧）。给「只认某个地址连进来的连接」这类用例用。
    public func host(_ address: String) -> any TransportFabric {
        InMemoryHost(network: self, address: address)
    }

    /// 端点的主机部分（最后一个冒号之前），按 `PeerAddress.normalized` 的写法。
    static func host(of endpoint: TransportEndpoint) -> String {
        let id = endpoint.id
        let host = id.lastIndex(of: ":").map { String(id[..<$0]) } ?? id
        return PeerAddress.normalized(host)
    }

    public func connect(
        to endpoint: TransportEndpoint, route: RouteHint
    ) async throws -> any Transport {
        try routeGate(route, endpoint.id)
        return try await connect(to: endpoint)
    }

    /// 按 `RouteHint` 校验登记的接口信息，不满足即拒（模拟绑错网卡连不上）。
    func routeGate(_ route: RouteHint, _ id: String) throws {
        let info: (kind: InterfaceKind, address: String?)?
        lock.lock()
        info = interfaces[id]
        lock.unlock()
        switch route {
        case .any:
            return
        case .interface(let kind):
            guard info?.kind == kind else { throw TransportError.refused }
        case .matchingSubnet(let peer):
            guard let address = info?.address, Self.sameSubnet24(address, peer) else {
                throw TransportError.refused
            }
        }
    }

    /// 两个 IPv4 是否同一 /24（前三段相同）。
    static func sameSubnet24(_ lhs: String, _ rhs: String) -> Bool {
        let left = lhs.split(separator: ".").prefix(3)
        let right = rhs.split(separator: ".").prefix(3)
        return left.count == 3 && Array(left) == Array(right)
    }

    /// 关监听口：放掉端点。连接流的结束、没被取走的连接的收尾在监听口自己那里（`InMemoryListener.close()`）。
    private func removeListener(_ id: String, serial: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        guard let current = listeners[id], current.serial == serial else { return }
        listeners[id] = nil
    }
}

/// 内存网络上的一台主机（见 `InMemoryFabric.host(_:)`）。
struct InMemoryHost: TransportFabric {
    let network: InMemoryFabric
    let address: String

    func listen(on endpoint: TransportEndpoint) throws -> any TransportListener {
        try network.listen(on: endpoint)
    }

    func connect(to endpoint: TransportEndpoint) async throws -> any Transport {
        try await network.connect(to: endpoint, from: address)
    }

    func connect(to endpoint: TransportEndpoint, route: RouteHint) async throws -> any Transport {
        try network.routeGate(route, endpoint.id)
        return try await network.connect(to: endpoint, from: address)
    }
}

/// 内存监听器。
public final class InMemoryListener: TransportListener, @unchecked Sendable {
    public let connections: AsyncStream<any Transport>
    public let port: UInt16
    /// 放掉端点、结束连接流，返回接进来了还没被取走的连接。
    private let onClose: @Sendable () -> [any Transport]

    init(
        endpoint: TransportEndpoint,
        connections: AsyncStream<any Transport>,
        onClose: @escaping @Sendable () -> [any Transport]
    ) {
        self.connections = connections
        // 端点 id 形如 "host:port" 时取 port，便于诊断；否则 0。
        self.port = UInt16(endpoint.id.split(separator: ":").last.map(String.init) ?? "") ?? 0
        self.onClose = onClose
    }

    /// 关监听口：放掉端点，连接流到头（真监听口关掉后连接流就结束；不结束的话，正等下一条连接的一方在仿真里
    /// 会一直等下去），接进来了还没被取走的连接关掉（真套接字上由内核和适配器关）。
    public func close() async {
        for transport in onClose() { await transport.close() }
    }
}
