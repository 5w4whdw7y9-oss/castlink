#if canImport(Network)
import CastLinkPorts
import Foundation
import Network

/// Apple 平台（iOS/macOS）的真实网络适配器：`TransportFabric` over Network.framework。
/// 端点格式与 `PosixTransportFabric` 相同：`"host:port"`，IPv6 字面量写成 `"[::1]:port"`。
///
/// 行为按在真实 Network.framework 上量到的结果来写，
/// 目标是与 `PosixTransportFabric` 通过同一套契约用例。
public final class NWTransportFabric: TransportFabric, @unchecked Sendable {
    private let queue = DispatchQueue(label: "castlink.nw", qos: .userInitiated)
    /// 连接超时（秒）。
    public let connectTimeoutSeconds: Int
    /// 对端持续不收数据多久后判定连接已死（秒）。由 `NWTransport` 自己计时，配多少就是多少。
    public let sendStallSeconds: Int

    private let failures = TransportConnectFailureLedger()
    private let notes: (any DiagnosticNotes)?

    /// - notes: 给了就记监听口就绪之后出的状况（`net.listener`，见 `NWTransportListener`）。
    public init(
        connectTimeoutSeconds: Int = 10, sendStallSeconds: Int = 5, notes: (any DiagnosticNotes)? = nil
    ) {
        self.connectTimeoutSeconds = connectTimeoutSeconds
        self.sendStallSeconds = sendStallSeconds
        self.notes = notes
    }

    public func lastConnectFailure(to endpoint: TransportEndpoint) -> TransportConnectFailure? {
        failures.last(endpoint)
    }

    public func connect(to endpoint: TransportEndpoint) async throws -> any Transport {
        try await connect(to: endpoint, route: .any)
    }

    /// 带路由约束的连接。约束满足不了（没有那种网卡、没有同网段的本地地址）时抛 `refused`，
    /// 与 `InMemoryFabric` 的语义一致。
    public func connect(to endpoint: TransportEndpoint, route: RouteHint) async throws -> any Transport {
        let host: String
        let port: NWEndpoint.Port
        do {
            (host, port) = try Self.split(endpoint)
        } catch {
            failures.failed(endpoint, TransportConnectFailure(reason: .other))
            throw error
        }
        let parameters = makeParameters()
        switch route {
        case .any:
            break
        case .interface(let kind):
            parameters.requiredInterfaceType = Self.interfaceType(kind)
        case .matchingSubnet(let peer):
            // 把本地地址钉在与对端同一 /24 的那块网卡上：iPhone 同时有蜂窝和热点时，系统默认路由未必走热点。
            guard let local = Self.localIPv4(inSameSubnet24As: peer) else {
                let failure = TransportConnectFailure(reason: .noLocalAddress)
                failures.failed(endpoint, failure)
                throw failure.error
            }
            parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(local), port: .any)
        }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: parameters)
        let transport = NWTransport(
            connection: connection, queue: queue, sendStallSeconds: sendStallSeconds, notes: notes)
        do {
            try await transport.waitUntilConnected()
        } catch {
            // 调用方取消时连接已经被收掉；报「取消」，与 BSD 套接字适配器一致。
            if Task.isCancelled { throw CancellationError() }
            if let failure = transport.connectFailure { failures.failed(endpoint, failure) }
            throw error
        }
        failures.connected(endpoint)
        return transport
    }

    public func listen(on endpoint: TransportEndpoint) throws -> any TransportListener {
        let (host, port) = try Self.split(endpoint)
        let parameters = makeParameters()
        parameters.allowLocalEndpointReuse = true
        let listener: NWListener
        do {
            if host == "0.0.0.0" || host == "::" {
                listener = try NWListener(using: parameters, on: port)
            } else {
                // 只在端点指定的地址上监听：不设的话 NWListener 会监听所有网卡。
                parameters.requiredLocalEndpoint = NWEndpoint.hostPort(
                    host: NWEndpoint.Host(host), port: port)
                listener = try NWListener(using: parameters)
            }
        } catch {
            throw TransportError.refused
        }
        return try NWTransportListener(
            listener: listener, queue: queue, sendStallSeconds: sendStallSeconds, notes: notes)
    }

    private func makeParameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.connectionTimeout = connectTimeoutSeconds
        // 对端不读数据时，默认选项下挂起的 send 永远等不到完成回调；设了它，连接会在停滞后进入 failed。
        // 只当兜底：系统按自己的探测节拍判定，实测配 5 秒是 5 秒、配 1 秒却 3 秒都不失败。
        // 准确的时限由 `NWTransport` 的停滞计时保证。
        tcp.persistTimeout = sendStallSeconds
        return NWParameters(tls: nil, tcp: tcp)
    }

    static func interfaceType(_ kind: InterfaceKind) -> NWInterface.InterfaceType {
        switch kind {
        case .wifi: return .wifi
        case .wiredEthernet: return .wiredEthernet
        case .cellular: return .cellular
        case .loopback: return .loopback
        case .other: return .other
        }
    }

    /// 本机已启用的网卡里，与 `peer` 处于同一 /24 的 IPv4 地址。蜂窝、VPN 网卡上的不算（见 `pickLocalIPv4`）。
    static func localIPv4(inSameSubnet24As peer: String) -> String? {
        pickLocalIPv4(inSameSubnet24As: peer, among: enabledIPv4Addresses())
    }

    /// 按给的次序，第一个和 `peer` 同一 /24、而且不在蜂窝或 VPN 网卡上的地址。
    ///
    /// 运营商和隧道也常用 `10.x`：蜂窝（`pdp_ip*`）或 VPN（`utun*`）的地址要是恰好和车机落在同一个 /24、又排在
    /// 前面，连接会被钉到车机根本连不到的那块网卡上。网卡是哪一类按 `LocalAddress.kind` 里
    /// 网卡名的口径。别的一律照旧算数：地址段不是私有段的网卡（少数热点这样分）、链路本地、回环——车机的地址
    /// 不会在 `127/8` 里，排除回环换不来什么，而同一 /24 这条路在只有回环的机器上要靠它验。
    static func pickLocalIPv4(inSameSubnet24As peer: String, among candidates: [LocalAddress]) -> String? {
        let wanted = peer.split(separator: ".")
        guard wanted.count == 4 else { return nil }
        let match = candidates.first { candidate in
            switch candidate.kind {
            case .cellular, .vpn: return false
            case .lan, .linkLocal, .loopback, .publicAddress: break
            }
            return candidate.address.split(separator: ".").prefix(3).elementsEqual(wanted.prefix(3))
        }
        return match?.address
    }

    /// 本机已启用网卡上的 IPv4 地址，按系统给的次序。
    private static func enabledIPv4Addresses() -> [LocalAddress] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [] }
        defer { freeifaddrs(list) }
        var found: [LocalAddress] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            cursor = entry.pointee.ifa_next
            guard let address = entry.pointee.ifa_addr, Int32(address.pointee.sa_family) == AF_INET,
                Int32(entry.pointee.ifa_flags) & Int32(IFF_UP) != 0
            else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let length = socklen_t(MemoryLayout<sockaddr_in>.size)
            guard getnameinfo(address, length, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0
            else { continue }
            let text = String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            // 只用来按同一 /24 挑，掩码用不着，填 24。
            let name = String(cString: entry.pointee.ifa_name)
            found.append(LocalAddress(interfaceName: name, address: text, prefixLength: 24))
        }
        return found
    }

    /// `"host:port"` / `"[v6]:port"` → (host, port)。
    static func split(_ endpoint: TransportEndpoint) throws -> (String, NWEndpoint.Port) {
        let id = endpoint.id
        guard let colon = id.lastIndex(of: ":"), let raw = UInt16(id[id.index(after: colon)...]),
            let port = NWEndpoint.Port(rawValue: raw)
        else { throw TransportError.refused }
        var host = String(id[..<colon])
        if host.hasPrefix("[") && host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        guard !host.isEmpty else { throw TransportError.refused }
        return (host, port)
    }
}

/// 一条 TCP 连接。
public final class NWTransport: Transport, @unchecked Sendable {
    private enum Phase {
        case connecting
        case connected
        /// 连接阶段就失败了：带着要抛给 `connect` 的错误。
        case failedToConnect(TransportError)
        /// 已不可用（本端关闭、对端关闭或出错）。
        case closed
    }

    /// 一条消息的完成回执：哪一块先报错就立刻以失败结束，最后一块处理完则成功；只结束一次。
    private final class SendTicket: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Error>?
        private var settled = false

        func install(_ continuation: CheckedContinuation<Void, Error>) {
            lock.withLock { self.continuation = continuation }
        }

        var isSettled: Bool { lock.withLock { settled } }

        func finish(failed: Bool) {
            let pending = lock.withLock { () -> CheckedContinuation<Void, Error>? in
                settled = true
                let current = continuation
                continuation = nil
                return current
            }
            if failed {
                pending?.resume(throwing: TransportError.closed)
            } else {
                pending?.resume()
            }
        }
    }

    /// 任务被取消后，一次 send 还可以用来写完数据的时间。
    private static let cancelGraceMillis = 100

    /// 一次交给系统的最大块。停滞判定看的是「有没有一块处理完」：块小，慢但活着的对端才不会被误判
    /// （64 KB 配 5 秒时限，相当于要求对端至少每秒收 13 KB）。
    private static let chunkBytes = 64 * 1024

    private let connection: NWConnection
    private let queue: DispatchQueue
    private let notes: (any DiagnosticNotes)?
    public let incoming: AsyncStream<Data>
    private let incomingContinuation: AsyncStream<Data>.Continuation
    private let lock = NSLock()
    private var phase = Phase.connecting
    private var connectWaiters: [CheckedContinuation<Void, Error>] = []
    /// 连接阶段就失败了的话，系统给的原因。须持锁读写。
    private var connectFailureBox: TransportConnectFailure?
    /// 一条消息的各块连续入队，不让别的 send 插进来。
    private let sendOrder = NSLock()
    /// 发送看门狗：在途几块、多久没有一块处理完、闹钟排着没有——规矩都在 `SendStallWatch` 里。须持 `lock` 读写。
    private var stallWatch: SendStallWatch
    private var rememberedPeer: String?
    /// 对端不收、在途的块一个时限里一块都没处理完，被我们判死：判死时卡了多少毫秒。
    private var stalledMillisAtDeath: Int?
    /// 是否由上层试验性暂停从底层连接继续读取（默认 false）。须持 `lock` 读写。
    private var readingPaused = false
    /// `receiveLoop` 因 `readingPaused == true` 暂挂未再发起下一次 `connection.receive`。须持 `lock` 读写。
    private var readLoopWaiting = false
    public var sendStalledMillis: Int? { lock.withLock { stalledMillisAtDeath } }
    /// 读循环起过几次。只该是一次（见 `handle`）；用例拿它核对。
    private var readLoopsStarted = 0
    var readLoops: Int { lock.withLock { readLoopsStarted } }

    /// 这个对象建起来的那一刻取的号：接进来的连接是系统把它交给监听口的那一刻（`newConnectionHandler`），
    /// 连出去的是开始连的那一刻。
    public let establishedOrder: UInt64? = TransportOrder.next()

    /// 对端地址。接进来的连接一建好就有；连出去的在连上之后有。连上时记一份，关闭之后照样读得到。
    public var peerAddress: String? {
        lock.withLock { rememberedPeer } ?? Self.address(of: connection.currentPath?.remoteEndpoint)
            ?? Self.address(of: connection.endpoint)
    }

    private static func address(of endpoint: NWEndpoint?) -> String? {
        guard case .hostPort(let host, _)? = endpoint else { return nil }
        switch host {
        case .ipv4(let address):
            return PeerAddress.normalized("\(address)")
        case .ipv6(let address):
            if let mapped = address.asIPv4 { return PeerAddress.normalized("\(mapped)") }
            return PeerAddress.normalized("\(address)")
        default:
            // 还只是个主机名：没解析出地址。
            return nil
        }
    }

    init(
        connection: NWConnection, queue: DispatchQueue, sendStallSeconds: Int,
        notes: (any DiagnosticNotes)? = nil
    ) {
        self.connection = connection
        self.queue = queue
        self.notes = notes
        self.stallWatch = SendStallWatch(stall: .seconds(Int64(max(1, sendStallSeconds))))
        var continuation: AsyncStream<Data>.Continuation!
        self.incoming = AsyncStream { continuation = $0 }
        self.incomingContinuation = continuation
        connection.stateUpdateHandler = { [weak self] state in
            self?.handle(state)
        }
        connection.start(queue: queue)
    }

    /// 等连接建立。失败时连接已被取消，抛出的是 `TransportError`。调用它的任务被取消时也会取消连接。
    func waitUntilConnected() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let settled: Result<Void, Error>? = lock.withLock {
                    switch phase {
                    case .connecting:
                        connectWaiters.append(continuation)
                        return nil
                    case .connected:
                        return .success(())
                    case .failedToConnect(let error):
                        return .failure(error)
                    case .closed:
                        return .failure(TransportError.closed)
                    }
                }
                if let settled { continuation.resume(with: settled) }
            }
        } onCancel: {
            self.shutDown()
        }
    }

    /// 连接的状态变了。系统在连接自己的队列上叫；不是 `private` 是为了用例能再喂一次 `ready`。
    func handle(_ state: NWConnection.State) {
        switch state {
        case .ready:
            let peer =
                Self.address(of: connection.currentPath?.remoteEndpoint)
                ?? Self.address(of: connection.endpoint)
            let (waiters, started) = lock.withLock { () -> ([CheckedContinuation<Void, Error>], Bool) in
                if rememberedPeer == nil { rememberedPeer = peer }
                guard case .connecting = phase else { return ([], false) }
                phase = .connected
                readLoopsStarted += 1
                return (takeConnectWaiters(), true)
            }
            waiters.forEach { $0.resume() }
            // 读循环只在头一次连上时起。同一条连接再报一次 `ready`（或者关了之后迟到的 `ready`）时不能再起一条：
            // 两条读循环同时往入站流里送，字节的先后就乱了，上面按帧读的全读错。
            if started { receiveLoop() }
        case .waiting(let error), .failed(let error):
            // 被拒绝、超时在 Network.framework 里进的是 waiting 而不是 failed，而且它会一直留在那里等网络
            // 变化后重试。这里一律当作失败，并且取消连接：
            // - 不取消，没连上的连接会留在后台；
            // - 已连上的连接进入 failed 后，挂起的 send 要等到 cancel 才会收到完成回调，否则永远不返回。
            let failure = Self.connectFailure(error)
            fail(with: failure.error, connectFailure: failure)
            connection.cancel()
        case .cancelled:
            fail(with: .closed)
        default:
            break
        }
    }

    /// 连接不可用了：还在等连接的调用方拿到 `error`，入站流结束。
    private func fail(with error: TransportError, connectFailure: TransportConnectFailure? = nil) {
        let waiters = lock.withLock { () -> [CheckedContinuation<Void, Error>] in
            switch phase {
            case .connecting:
                phase = .failedToConnect(error)
                connectFailureBox = connectFailure
            case .connected:
                phase = .closed
            case .failedToConnect, .closed:
                break
            }
            return takeConnectWaiters()
        }
        waiters.forEach { $0.resume(throwing: error) }
        incomingContinuation.finish()
    }

    /// 须持锁调用。
    private func takeConnectWaiters() -> [CheckedContinuation<Void, Error>] {
        let waiters = connectWaiters
        connectWaiters = []
        return waiters
    }

    /// 系统说的没连上的原因。抛哪一种 `TransportError` 由它定（`TransportConnectFailure.error`）：
    /// 只有超时和本地地址被占单分，其余——连同域名解析、TLS 那两类——都是 `refused`。
    static func connectFailure(_ error: NWError) -> TransportConnectFailure {
        if case .posix(let code) = error { return .system(code.rawValue) }
        return TransportConnectFailure(reason: .other)
    }

    /// 连接阶段就失败了的话，系统给的原因；连上过、调用方自己收掉的是 nil。
    var connectFailure: TransportConnectFailure? { lock.withLock { connectFailureBox } }

    public func setReadingPaused(_ paused: Bool) {
        let shouldResume = lock.withLock { () -> Bool in
            readingPaused = paused
            guard !paused, readLoopWaiting, case .connected = phase else { return false }
            readLoopWaiting = false
            return true
        }
        if shouldResume {
            queue.async { [weak self] in self?.receiveLoop() }
        }
    }

    private func receiveLoop() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) {
            [weak self] data, _, complete, error in
            guard let self else { return }
            if let data, !data.isEmpty { self.incomingContinuation.yield(data) }
            if complete || error != nil {
                // 对端关了（或出错）：与 PosixTransport 一样，整条连接就此作废，之后的 send 抛 closed。
                self.shutDown()
                return
            }
            let shouldContinue = self.lock.withLock { () -> Bool in
                guard case .connected = self.phase else {
                    self.readLoopWaiting = false
                    return false
                }
                if self.readingPaused {
                    self.readLoopWaiting = true
                    return false
                }
                return true
            }
            if shouldContinue { self.receiveLoop() }
        }
    }

    public func send(_ data: Data) async throws {
        let usable = lock.withLock { () -> Bool in
            switch phase {
            case .connecting, .connected: return true
            case .failedToConnect, .closed: return false
            }
        }
        guard usable else { throw TransportError.closed }
        guard !data.isEmpty else { return }
        let ticket = SendTicket()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                ticket.install(continuation)
                sendOrder.withLock {
                    noteEnqueued((data.count + Self.chunkBytes - 1) / Self.chunkBytes)
                    var offset = data.startIndex
                    while offset < data.endIndex {
                        let end = min(offset + Self.chunkBytes, data.endIndex)
                        let isLast = end == data.endIndex
                        // 完成回调跑在适配器的队列上，那时 sendOrder 早已放开：回调里叫醒调用方不在锁里。
                        connection.send(
                            content: data[offset..<end],
                            completion: .contentProcessed { [weak self] error in
                                self?.noteProcessed()
                                if error != nil {
                                    ticket.finish(failed: true)
                                } else if isLast {
                                    ticket.finish(failed: false)
                                }
                            })
                        offset = end
                    }
                }
            }
        } onCancel: {
            // 调用方取消了：给这次 send 一点时间写完（收尾时从已取消的任务里发的最后一条消息照常送出）。
            // 到时还没写完，说明对端不收。数据已经交给系统、撤不回来，只能把连接收掉：
            // 在途的块随即带着错误回调，send 抛 `closed`。
            queue.asyncAfter(deadline: .now() + .milliseconds(Self.cancelGraceMillis)) { [weak self] in
                if !ticket.isSettled { self?.shutDown() }
            }
        }
    }

    /// 看门狗用的钟：和 `queue.asyncAfter` 是同一只（进程被冻着时照走，整机睡着时停）。
    private static func now() -> Instant {
        Instant(nanos: Int64(truncatingIfNeeded: DispatchTime.now().uptimeNanoseconds))
    }

    private func noteEnqueued(_ chunks: Int) {
        let arm = lock.withLock { stallWatch.enqueued(chunks, at: Self.now()) }
        if let arm { scheduleStallCheck(after: arm) }
    }

    private func noteProcessed() {
        lock.withLock { stallWatch.processed(at: Self.now()) }
    }

    private func scheduleStallCheck(after delay: TimeSpan) {
        queue.asyncAfter(deadline: .now() + .nanoseconds(Int(delay.nanos))) { [weak self] in
            self?.checkStall()
        }
    }

    /// 有块在途而一个时限内一块都没处理完：对端不收，判死。连接一取消，在途的块都会带着错误回调。
    /// 闹钟睡过头了（进程被冻过）的那一下不判，记一笔、一秒后再看——见 `SendStallWatch`。
    private func checkStall() {
        let now = Self.now()
        let verdict = lock.withLock { () -> SendStallWatch.Verdict in
            switch phase {
            case .connecting:
                return .lookAgain(after: stallWatch.stillConnecting(at: now))
            case .failedToConnect, .closed:
                stallWatch.closed()
                return .idle
            case .connected:
                let verdict = stallWatch.fired(at: now)
                if case .dead(let quiet) = verdict, stalledMillisAtDeath == nil {
                    stalledMillisAtDeath = Int(quiet.nanos / 1_000_000)
                }
                return verdict
            }
        }
        switch verdict {
        case .idle:
            break
        case .dead:
            shutDown()
        case .lookAgain(let delay):
            scheduleStallCheck(after: delay)
        case .overslept(let late, let quiet, let delay):
            notes?.record(
                DiagnosticNote(
                    topic: "net.send.overslept",
                    fields: [
                        .init("lateMs", "\(late.nanos / 1_000_000)"),
                        .init("quietMs", "\(quiet.nanos / 1_000_000)"),
                        .init("inFlight", "\(lock.withLock { stallWatch.inFlight })"),
                        .init("local", Self.port(of: connection.currentPath?.localEndpoint)),
                        .init("remote", Self.port(of: connection.currentPath?.remoteEndpoint)),
                    ]))
            scheduleStallCheck(after: delay)
        }
    }

    /// 端点的端口号（记录里认是哪一条口）；说不出来写 `-`。
    private static func port(of endpoint: NWEndpoint?) -> String {
        guard case .hostPort(_, let port)? = endpoint else { return "-" }
        return "\(port.rawValue)"
    }

    /// 关闭：入站流立刻结束，之后的 send 抛 `closed`；已经交给系统的数据会先送达再断开。
    public func close() async {
        shutDown()
    }

    /// 监听口关闭时，这条连接还没被使用方取走：直接关掉。
    func abandon() {
        shutDown()
    }

    private func shutDown() {
        fail(with: .closed)
        connection.cancel()
    }
}

/// TCP 监听器。构造时等监听器就绪，所以 `port` 一拿到就是实际端口，端口被占用等错误在构造时抛出。
///
/// 就绪之后又出状况（规矩在 `ListenerUpkeep`）：系统说「在等网络」的不当场关，给 10 秒，回来了接着用；
/// 系统说坏了的、等过了 10 秒的，停止监听、连接流结束——由拿着它的人重新监听。每一种记一笔
/// `net.listener state=waiting|recovered|gaveUp|failed port= [code=]`：App 在后台被系统挂起、监听口被收回
/// 之后是哪一种，真机上还没见过，有了这一笔才看得出来。
public final class NWTransportListener: TransportListener, @unchecked Sendable {
    public let connections: AsyncStream<any Transport>
    public let port: UInt16
    private let state: ListenerState

    /// 监听器的状态回调与 `listen` / `close` 之间共享的状态。
    private final class ListenerState: @unchecked Sendable {
        private let condition = NSCondition()
        private var listener: NWListener?
        private var startup: Result<Void, TransportError>?
        private var upkeep = ListenerUpkeep()
        private var notedPort: UInt16 = 0
        private var loss: TransportListenerLoss?
        private var cancelled = false
        private var closeWaiters: [CheckedContinuation<Void, Never>] = []

        init(_ listener: NWListener) {
            self.listener = listener
        }

        /// 监听开起来之后的实际端口（记录里用）。
        var port: UInt16 {
            get {
                condition.lock()
                defer { condition.unlock() }
                return notedPort
            }
            set {
                condition.lock()
                notedPort = newValue
                condition.unlock()
            }
        }

        /// 监听口自己没了的那一种；调用方关的、还开着的是 nil。
        var lost: TransportListenerLoss? {
            condition.lock()
            defer { condition.unlock() }
            return loss
        }

        func lose(_ how: TransportListenerLoss) {
            condition.lock()
            if loss == nil, !cancelled { loss = how }
            condition.unlock()
        }

        /// 系统报了一种状态：照规矩该做什么。
        func actions(for event: ListenerUpkeep.Event) -> [ListenerUpkeep.Action] {
            condition.lock()
            defer { condition.unlock() }
            // 已经停止监听了（调用方关的、或者上一次出状况关的）：之后才到的状态和到点的宽限都不再理——
            // 不然「在等网络」的那 10 秒里被关掉的监听口，到点还会多记一笔 gaveUp。
            guard !cancelled else { return [] }
            return upkeep.handle(event)
        }

        func settleStartup(_ result: Result<Void, TransportError>) {
            condition.lock()
            if startup == nil { startup = result }
            condition.broadcast()
            condition.unlock()
        }

        /// 阻塞到监听器就绪或失败。状态回调跑在适配器自己的队列上，不会和调用方互相等待。
        func waitForStartup(seconds: TimeInterval) -> Result<Void, TransportError> {
            condition.lock()
            defer { condition.unlock() }
            let deadline = Date().addingTimeInterval(seconds)
            while startup == nil, condition.wait(until: deadline) {}
            return startup ?? .failure(.timedOut)
        }

        func cancelListener() {
            condition.lock()
            let current = listener
            condition.unlock()
            current?.cancel()
        }

        func markCancelled() {
            condition.lock()
            cancelled = true
            listener = nil
            let waiters = closeWaiters
            closeWaiters = []
            condition.unlock()
            waiters.forEach { $0.resume() }
        }

        func waitUntilCancelled() async {
            await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
                condition.lock()
                if cancelled {
                    condition.unlock()
                    waiter.resume()
                } else {
                    closeWaiters.append(waiter)
                    condition.unlock()
                }
            }
        }
    }

    init(
        listener: NWListener, queue: DispatchQueue, sendStallSeconds: Int,
        notes: (any DiagnosticNotes)? = nil
    ) throws {
        // 接进来、还没被取走的连接。`connections` 从这里取；关闭时剩下的由监听口关掉。
        let pending = AcceptQueue<NWTransport>()
        self.connections = AsyncStream(unfolding: { await pending.next() })
        let state = ListenerState(listener)
        self.state = state

        listener.newConnectionHandler = { connection in
            let transport = NWTransport(
                connection: connection, queue: queue, sendStallSeconds: sendStallSeconds, notes: notes)
            if !pending.push(transport) { transport.abandon() }
        }
        // 照 `ListenerUpkeep` 说的办。端口被占用、地址不可用都是就绪之前从「在等」「坏了」报上来的。
        @Sendable func carryOut(_ actions: [ListenerUpkeep.Action], error: NWError?, lateMillis: Int64? = nil)
        {
            for action in actions {
                switch action {
                case .started:
                    state.settleStartup(.success(()))
                case .startupFailed:
                    if case .posix(let code)? = error, code == .EADDRINUSE {
                        state.settleStartup(.failure(.addressInUse))
                    } else {
                        state.settleStartup(.failure(.refused))
                    }
                case .stop(let loss):
                    if let loss { state.lose(loss) }
                    state.cancelListener()
                case .armGrace(let ticket, let after):
                    // 和 `asyncAfter` 同一只钟：到点时拿它认这只闹钟晚没晚（进程被冻过就晚）。
                    let due = Instant(
                        nanos: Int64(truncatingIfNeeded: DispatchTime.now().uptimeNanoseconds)
                    ).adding(after)
                    queue.asyncAfter(deadline: .now() + .nanoseconds(Int(after.nanos))) {
                        let now = Instant(
                            nanos: Int64(truncatingIfNeeded: DispatchTime.now().uptimeNanoseconds))
                        let late = Overslept.lateness(due: due, now: now)
                        carryOut(
                            state.actions(for: .graceOver(ticket: ticket, overslept: late != nil)),
                            error: nil, lateMillis: late.map { $0.nanos / 1_000_000 })
                    }
                case .note(let what):
                    var fields: [DiagnosticNote.Field] = [
                        .init("state", what), .init("port", "\(state.port)"),
                    ]
                    if case .posix(let code)? = error { fields.append(.init("code", "\(code.rawValue)")) }
                    if what == "overslept", let lateMillis { fields.append(.init("lateMs", "\(lateMillis)")) }
                    notes?.record(DiagnosticNote(topic: "net.listener", fields: fields))
                }
            }
        }
        listener.stateUpdateHandler = { update in
            switch update {
            case .ready:
                carryOut(state.actions(for: .ready), error: nil)
            case .waiting(let error):
                carryOut(state.actions(for: .waiting), error: error)
            case .failed(let error):
                carryOut(state.actions(for: .failed), error: error)
            case .cancelled:
                state.settleStartup(.failure(.closed))
                // 接进来了但没人取走的连接：没有人会再来取，由监听口关掉，对端不必干等。
                pending.finish().forEach { $0.abandon() }
                state.markCancelled()
            default:
                break
            }
        }
        listener.start(queue: queue)

        switch state.waitForStartup(seconds: 5) {
        case .success:
            self.port = listener.port?.rawValue ?? 0
            state.port = self.port
        case .failure(let error):
            state.cancelListener()
            throw error
        }
    }

    public var lost: TransportListenerLoss? { state.lost }

    /// 停止监听；返回时端口已释放（可立即重新绑定）。
    public func close() async {
        state.cancelListener()
        await state.waitUntilCancelled()
    }
}
#endif
