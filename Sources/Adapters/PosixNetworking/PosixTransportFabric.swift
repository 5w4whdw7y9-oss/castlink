#if canImport(Glibc) || canImport(Musl) || canImport(Darwin)
import CastLinkPorts
import Foundation

#if canImport(Glibc)
import Glibc
private let streamSocketType = Int32(SOCK_STREAM.rawValue)
private let sendFlags = Int32(MSG_NOSIGNAL)
#elseif canImport(Musl)
import Musl
private let streamSocketType = Int32(SOCK_STREAM)
private let sendFlags = Int32(MSG_NOSIGNAL)
#else
import Darwin
private let streamSocketType = SOCK_STREAM
private let sendFlags: Int32 = 0  // Darwin 没有 MSG_NOSIGNAL，改用 SO_NOSIGPIPE 套接字选项
#endif

// 下面的类型里有同名方法（connect/send/close/listen），libc 的同名函数在文件作用域包一层再用。
private func socketConnect(_ fd: Int32, _ address: UnsafePointer<sockaddr>?, _ length: socklen_t) -> Bool {
    connect(fd, address, length) == 0
}
/// 套接字是非阻塞的：缓冲满了立刻返回 -1（EAGAIN），由调用方自己 `poll` 等可写。
/// 不靠 `MSG_DONTWAIT`：macOS 12 上实测带着这个标志的 `send` 照样阻塞。
private func socketSend(_ fd: Int32, _ bytes: UnsafeRawPointer, _ count: Int) -> Int {
    send(fd, bytes, count, sendFlags)
}
private func socketListen(_ fd: Int32) -> Bool { listen(fd, 64) == 0 }
private func socketClose(_ fd: Int32) { _ = close(fd) }
private func setNonBlocking(_ fd: Int32, _ enabled: Bool) {
    let flags = fcntl(fd, F_GETFL, 0)
    _ = fcntl(fd, F_SETFL, enabled ? flags | O_NONBLOCK : flags & ~O_NONBLOCK)
}

/// BSD socket 的 `TransportFabric`：Linux / macOS 上的真实 TCP（阻塞 I/O + 专用线程）。
/// 端点格式沿用约定 `"host:port"`；IPv6 字面量写成 `"[::1]:port"`。
///
/// 用途：开发机上跑真实网络（`castlink-preview`、回环集成测试、Linux 部署）。iOS 上用
/// `NWTransportFabric`（Network.framework）。两者实现同一个端口，上层代码不变。
///
/// Linux 上编译并实测；Darwin 分支在 macOS 上编译并通过传输契约（`TransportContract`）。
public final class PosixTransportFabric: TransportFabric, Sendable {
    /// 连接超时。
    public let connectTimeoutMillis: Int32
    /// 对端不收数据、`send` 一点都写不进去的状态持续这么久，即判定连接已死。
    public let sendTimeoutMillis: Int32

    private let failures = TransportConnectFailureLedger()

    public init(connectTimeoutMillis: Int32 = 10_000, sendTimeoutMillis: Int32 = 5_000) {
        self.connectTimeoutMillis = connectTimeoutMillis
        self.sendTimeoutMillis = sendTimeoutMillis
    }

    public func lastConnectFailure(to endpoint: TransportEndpoint) -> TransportConnectFailure? {
        failures.last(endpoint)
    }

    /// 没连上：带着原因从干活的线程里出来，记进账本之后换成 `TransportError` 抛给调用方。
    private struct ConnectFailed: Error {
        var failure: TransportConnectFailure
    }

    /// 调用它的任务被取消时，正在等对端应答的连接立刻放弃（不到 0.1 秒），抛 `CancellationError`。
    /// 域名解析那一步取消不了；端点写的是地址时没有这一步。
    public func connect(to endpoint: TransportEndpoint) async throws -> any Transport {
        let host: String
        let port: UInt16
        do {
            (host, port) = try Self.split(endpoint)
        } catch {
            failures.failed(endpoint, TransportConnectFailure(reason: .other))
            throw error
        }
        let timeout = connectTimeoutMillis
        let sendTimeout = sendTimeoutMillis
        let cancelled = Flag()
        let failures = failures
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<any Transport, Error>) in
                Thread.detachNewThread {
                    do {
                        let fd = try Self.connectBlocking(
                            host: host, port: port, timeoutMillis: timeout, cancelled: cancelled)
                        failures.connected(endpoint)
                        continuation.resume(returning: PosixTransport(fd: fd, sendTimeoutMillis: sendTimeout))
                    } catch let failed as ConnectFailed {
                        failures.failed(endpoint, failed.failure)
                        continuation.resume(throwing: failed.failure.error)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            cancelled.set()
        }
    }

    /// 「调用方不等了」的标记：取消回调置位，干活的线程每隔几十毫秒看一眼。
    final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var raised = false
        var isSet: Bool { lock.withLock { raised } }
        func set() { lock.withLock { raised = true } }
    }

    /// 等描述符可读写时每次最多睡这么久，好回头看一眼取消标记。
    static let pollSliceMillis: Int32 = 50

    public func listen(on endpoint: TransportEndpoint) throws -> any TransportListener {
        let (host, port) = try Self.split(endpoint)
        return try PosixListener(host: host, port: port, sendTimeoutMillis: sendTimeoutMillis)
    }

    /// `"host:port"` / `"[v6]:port"` → (host, port)。
    static func split(_ endpoint: TransportEndpoint) throws -> (String, UInt16) {
        let id = endpoint.id
        guard let colon = id.lastIndex(of: ":"), let port = UInt16(id[id.index(after: colon)...]) else {
            throw TransportError.refused
        }
        var host = String(id[..<colon])
        if host.hasPrefix("[") && host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        guard !host.isEmpty else { throw TransportError.refused }
        return (host, port)
    }

    /// 解析地址（`passive` 为监听用）。调用方负责 `freeaddrinfo`。
    static func resolve(host: String, port: UInt16, passive: Bool) throws -> UnsafeMutablePointer<addrinfo> {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = streamSocketType
        hints.ai_flags = AI_NUMERICSERV | (passive ? AI_PASSIVE : 0)
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &result) == 0, let result else {
            throw TransportError.refused
        }
        return result
    }

    private static func connectBlocking(
        host: String, port: UInt16, timeoutMillis: Int32, cancelled: Flag
    ) throws -> Int32 {
        let addresses: UnsafeMutablePointer<addrinfo>
        do {
            addresses = try resolve(host: host, port: port, passive: false)
        } catch {
            throw ConnectFailed(failure: TransportConnectFailure(reason: .other))
        }
        defer { freeaddrinfo(addresses) }
        // 一个地址都没试成（解析出来的地址建不了套接字）时就是它。
        var last = TransportConnectFailure(reason: .other)
        var cursor: UnsafeMutablePointer<addrinfo>? = addresses
        while let info = cursor {
            cursor = info.pointee.ai_next
            if cancelled.isSet { throw CancellationError() }
            let fd = socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
            guard fd >= 0 else { continue }
            // 非阻塞 connect + poll 实现超时，连上后恢复阻塞。
            setNonBlocking(fd, true)
            var connected = socketConnect(fd, info.pointee.ai_addr, info.pointee.ai_addrlen)
            let failedAtOnce = connected ? 0 : errno
            if !connected, failedAtOnce == EINPROGRESS {
                // 分成小段等：一段一段地睡，每段之间看一眼调用方是不是已经不等了。
                var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                var waited: Int32 = 0
                var ready: Int32 = 0
                while ready == 0, waited < timeoutMillis {
                    if cancelled.isSet {
                        socketClose(fd)
                        throw CancellationError()
                    }
                    let slice = min(pollSliceMillis, timeoutMillis - waited)
                    ready = poll(&descriptor, 1, slice)
                    if ready < 0, errno == EINTR {
                        ready = 0
                        continue
                    }
                    if ready == 0 { waited += slice }
                }
                if ready == 0 {
                    last = TransportConnectFailure(reason: .timedOut)
                } else if ready > 0 {
                    var socketError: Int32 = 0
                    var length = socklen_t(MemoryLayout<Int32>.size)
                    getsockopt(fd, SOL_SOCKET, SO_ERROR, &socketError, &length)
                    connected = socketError == 0
                    if !connected { last = .system(socketError) }
                } else {
                    last = TransportConnectFailure(reason: .other)
                }
            } else if !connected {
                last = .system(failedAtOnce)
            }
            if connected {
                // 连上的同时调用方取消了：这条连接没有人要。
                if cancelled.isSet {
                    socketClose(fd)
                    throw CancellationError()
                }
                setNonBlocking(fd, false)
                return fd
            }
            socketClose(fd)
        }
        throw ConnectFailed(failure: last)
    }

    /// 本机非回环 IPv4 地址（给人看「用浏览器打开 http://<IP>:<端口>/」用）。
    public static func localIPv4Addresses() -> [String] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [] }
        defer { freeifaddrs(list) }
        var addresses: [String] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            cursor = entry.pointee.ifa_next
            guard let address = entry.pointee.ifa_addr, Int32(address.pointee.sa_family) == AF_INET,
                Int32(entry.pointee.ifa_flags) & Int32(IFF_UP) != 0,
                Int32(entry.pointee.ifa_flags) & Int32(IFF_LOOPBACK) == 0
            else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let length = socklen_t(MemoryLayout<sockaddr_in>.size)
            if getnameinfo(address, length, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                let text = String(
                    decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
                if !addresses.contains(text) { addresses.append(text) }
            }
        }
        return addresses
    }
}

/// 一条 TCP 连接。读：专用线程阻塞读并投递到 `incoming`；写：串行队列上整段写完（多个 `send` 不会交错）。
public final class PosixTransport: Transport, @unchecked Sendable {
    public let incoming: AsyncStream<Data>
    public let peerAddress: String?
    /// 这个对象建起来的那一刻取的号：接进来的连接是 `accept` 返回的那一刻，连出去的是连上的那一刻。
    public let establishedOrder: UInt64? = TransportOrder.next()
    private let continuation: AsyncStream<Data>.Continuation
    private let fd: Int32
    private let writeQueue = DispatchQueue(label: "castlink.posix.write")
    private let lock = NSLock()
    /// 已请求关闭（或读端已结束）：此后 `send` 直接失败。
    private var closing = false
    /// 请求关闭的时刻（单调纳秒）；读线程据此限时等对端 FIN。
    private var closeRequestedAt: UInt64?
    /// 只在 `writeQueue` 上读写。
    private var descriptorClosed = false
    /// 对端不收、写不进去满了时限，被我们判死：判死时卡了多少毫秒。
    private var stalledMillisAtDeath: Int?
    /// 是否由上层试验性暂停从内核套接字继续读取（默认 false）。须持 `lock` 读写。
    private var readingPaused = false

    public var sendStalledMillis: Int? { lock.withLock { stalledMillisAtDeath } }

    public func setReadingPaused(_ paused: Bool) {
        lock.withLock { readingPaused = paused }
    }

    /// 套接字对端的地址（`getpeername`），写成 `PeerAddress.normalized` 的样子。问不出来返回 nil。
    static func peerAddress(of fd: Int32) -> String? {
        var storage = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let asked = withUnsafeMutablePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getpeername(fd, $0, &length) }
        }
        guard asked == 0 else { return nil }
        var host = [CChar](repeating: 0, count: 1025)
        let named = withUnsafePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getnameinfo($0, length, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
            }
        }
        guard named == 0 else { return nil }
        let text = String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return PeerAddress.normalized(text)
    }

    /// 对端一直不收数据时，写不进去的状态最多持续这么久，超时即判定连接已死。有进展就重新计时。
    private let sendTimeoutMillis: Int32
    /// 主动关闭后，最多等对端这么久来完成四次挥手，然后强制回收。
    static let lingerNanos: UInt64 = 2_000_000_000

    init(fd: Int32, sendTimeoutMillis: Int32) {
        self.fd = fd
        self.sendTimeoutMillis = sendTimeoutMillis
        // 趁连接还在的时候问一次，之后关了也读得到。
        self.peerAddress = Self.peerAddress(of: fd)
        var continuation: AsyncStream<Data>.Continuation!
        self.incoming = AsyncStream { continuation = $0 }
        self.continuation = continuation

        var on: Int32 = 1
        let size = socklen_t(MemoryLayout<Int32>.size)
        setsockopt(fd, Int32(IPPROTO_TCP), TCP_NODELAY, &on, size)
        setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &on, size)
        #if canImport(Darwin)
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, size)
        #endif
        // 读写都自己 poll：写要能按时限判停滞，读要能定期查关闭时限。
        setNonBlocking(fd, true)

        Thread.detachNewThread { [self] in readLoop() }
    }

    /// 调用它的任务被取消之后，这次 send 还有 `cancelGraceMillis` 的时间把数据写完（写得动的话照常成功：
    /// 收尾时从已取消的任务里发的最后一条消息不会因此丢掉）。到时还没写完就放手：
    /// - 还排在别的 send 后面、一个字节都没写：抛 `CancellationError`，连接不受影响；
    /// - 已经写了一部分、卡在对端不收上：连接就此作废（对端收到的是半条消息），抛 `TransportError.closed`。
    public func send(_ data: Data) async throws {
        let ticket = SendTicket()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (waiter: CheckedContinuation<Void, Error>) in
                ticket.install(waiter)
                writeQueue.async { [self] in
                    guard ticket.begin() else { return }  // 排队时被取消、宽限已过：已经交代过了
                    guard !descriptorClosed, !lock.withLock({ closing }) else {
                        return ticket.finish(.failure(TransportError.closed))
                    }
                    var stalledOut: Int32?
                    let failed = data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Bool in
                        guard let base = raw.baseAddress else { return false }
                        var offset = 0
                        // 连续写不进去的时间。有进展就清零。
                        var stalledMillis: Int32 = 0
                        while offset < raw.count {
                            let written = socketSend(fd, base + offset, raw.count - offset)
                            if written > 0 {
                                offset += written
                                stalledMillis = 0
                                continue
                            }
                            if written < 0, errno == EINTR { continue }
                            guard written < 0, errno == EAGAIN || errno == EWOULDBLOCK else { return true }
                            // 缓冲满了：等可写，最多等一个时限。不用 SO_SNDTIMEO——它按每次系统调用计时，
                            // 写了一部分再等满时限会算作成功返回，下一次调用再等一轮，实际上限成了两三倍
                            // （实测 Linux 10 秒、macOS 15 秒）。分成小段等，每段之间看一眼调用方还等不等。
                            if ticket.abandoned { return true }
                            if closeGraceIsOver() { return true }  // 连接已经关了，这次写还卡着：不等了
                            if stalledMillis >= sendTimeoutMillis {  // 对端不收，判死
                                stalledOut = stalledMillis
                                return true
                            }
                            let slice = min(
                                PosixTransportFabric.pollSliceMillis, sendTimeoutMillis - stalledMillis)
                            var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                            let ready = poll(&descriptor, 1, slice)
                            if ready < 0, errno == EINTR { continue }
                            if ready < 0 { return true }
                            if ready == 0 { stalledMillis += slice }
                        }
                        return false
                    }
                    guard failed else { return ticket.finish(.success(())) }
                    lock.withLock {
                        closing = true
                        if let stalledOut, stalledMillisAtDeath == nil {
                            stalledMillisAtDeath = Int(stalledOut)
                        }
                    }
                    shutdown(fd, Int32(SHUT_RDWR))  // 读线程随即拿到 EOF 并回收
                    ticket.finish(.failure(TransportError.closed))
                }
            }
        } onCancel: {
            // 给它一点时间写完；到时还没完再放手。
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(Self.cancelGraceMillis)) {
                ticket.giveUp()
            }
        }
    }

    /// 任务被取消后（或连接被关掉后），一次 send 还可以用来写完数据的时间。
    static let cancelGraceMillis = 100

    /// `close()` 已经过去了一个宽限：还卡着的写不再等。
    private func closeGraceIsOver() -> Bool {
        guard let requestedAt = lock.withLock({ closeRequestedAt }) else { return false }
        return DispatchTime.now().uptimeNanoseconds - requestedAt > UInt64(Self.cancelGraceMillis) * 1_000_000
    }

    /// 一次 send 的回执：只交代一次。调用方取消并过了宽限之后，没开始写的当场以取消结束，
    /// 已经在写的由写的那一头看到 `abandoned` 后放手。
    private final class SendTicket: @unchecked Sendable {
        private let lock = NSLock()
        private var waiter: CheckedContinuation<Void, Error>?
        private var begun = false
        private var settled = false
        private var givenUp = false

        func install(_ continuation: CheckedContinuation<Void, Error>) {
            // 任务早就取消了、机器又忙：宽限可能在续体装上之前就过了。那就当场交代。
            let alreadyGivenUp = lock.withLock { () -> Bool in
                guard !settled else { return true }
                waiter = continuation
                return false
            }
            if alreadyGivenUp { continuation.resume(throwing: CancellationError()) }
        }

        /// 写队列轮到这次 send。返回 false：它已经以取消结束了，跳过。
        func begin() -> Bool {
            lock.withLock {
                guard !settled else { return false }
                begun = true
                return true
            }
        }

        /// 调用方不等了、宽限也过了，而数据还没写完。
        var abandoned: Bool { lock.withLock { givenUp } }

        func giveUp() {
            let pending: CheckedContinuation<Void, Error>? = lock.withLock {
                guard !settled else { return nil }
                givenUp = true
                // 已经在写：让写的那一头去收场（它知道写了多少、连接还能不能用）。
                guard !begun else { return nil }
                settled = true
                defer { waiter = nil }
                return waiter
            }
            pending?.resume(throwing: CancellationError())
        }

        func finish(_ result: Result<Void, Error>) {
            let pending: CheckedContinuation<Void, Error>? = lock.withLock {
                guard !settled else { return nil }
                settled = true
                defer { waiter = nil }
                return waiter
            }
            pending?.resume(with: result)
        }
    }

    /// 优雅关闭：立刻结束 `incoming`，发 FIN（已排队的数据会先送达），读线程限时等对端 FIN 后回收描述符。
    /// 不直接 close：接收缓冲里若有未读数据，直接 close 会发 RST，可能让对端丢掉刚收到的数据。
    /// 关的时候如果有一次 `send` 正卡在对端不收上，给它 0.1 秒，还写不动就让它失败，不拖到停滞时限。
    public func close() async {
        closeNow()
    }

    /// `close()` 的同步形式：监听口关闭时要在自己的线程上关掉没被取走的连接。
    func closeNow() {
        let first = lock.withLock { () -> Bool in
            guard !closing else { return false }
            closing = true
            closeRequestedAt = DispatchTime.now().uptimeNanoseconds
            return true
        }
        continuation.finish()
        guard first else { return }
        // 排在已入队的写之后再发 FIN，保证 close 之前的 send 都发得出去。
        writeQueue.async { [self] in
            if !descriptorClosed { shutdown(fd, Int32(SHUT_WR)) }
        }
    }

    private func readLoop() {
        let capacity = 64 * 1024
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 1)
        defer { buffer.deallocate() }
        while true {
            // 主动关闭后只限时等对端 FIN。每轮都查（不只在空闲时查）：对端若一直在发数据，
            // 也不能让这个线程无限期地陪读下去。
            if let requestedAt = lock.withLock({ closeRequestedAt }),
                DispatchTime.now().uptimeNanoseconds - requestedAt > Self.lingerNanos
            {
                break
            }
            if lock.withLock({ readingPaused && !closing }) {
                usleep(10_000)
                continue
            }
            // 带超时的 poll：既等数据，也保证上面的限时检查能定期跑到。
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, 250)
            if ready < 0, errno == EINTR { continue }
            if ready < 0 { break }
            if ready == 0 { continue }
            if lock.withLock({ readingPaused && !closing }) {
                usleep(10_000)
                continue
            }
            let count = recv(fd, buffer, capacity, 0)
            if count > 0 {
                // 关闭请求之后到的数据只读掉、不再投递。
                if !lock.withLock({ closing }) {
                    continuation.yield(Data(bytes: buffer, count: count))
                }
            } else if count < 0, errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK {
                continue  // 非阻塞套接字：poll 报可读之后数据又没了，回去再等
            } else {
                break  // 0 = 对端 FIN；负数 = 出错
            }
        }
        lock.withLock { closing = true }
        continuation.finish()
        // 先让可能卡在 send 里的写立刻失败，再到写队列上回收描述符（此后不会再有线程碰它）。
        shutdown(fd, Int32(SHUT_RDWR))
        writeQueue.sync {
            socketClose(fd)
            descriptorClosed = true
        }
    }
}

/// TCP 监听器：专用线程 `accept`，新连接投递到 `connections`。
public final class PosixListener: TransportListener, @unchecked Sendable {
    public let connections: AsyncStream<any Transport>
    public let port: UInt16
    /// 接进来、还没被取走的连接。`connections` 从这里取；关闭时剩下的由监听口关掉。
    private let pending = AcceptQueue<PosixTransport>()
    private let fd: Int32
    /// 叫醒管道：`close()` 写 1 字节立即唤醒 `poll`，避免每次关闭白等 100 ms；描述符紧张创建失败时为 -1，自动退回定时 `poll`。
    private let wakeRead: Int32
    private let wakeWrite: Int32
    private let sendTimeoutMillis: Int32
    private let lock = NSLock()
    private var closeRequested = false
    private var finished = false
    private var closeWaiters: [CheckedContinuation<Void, Never>] = []

    init(host: String, port: UInt16, sendTimeoutMillis: Int32) throws {
        self.sendTimeoutMillis = sendTimeoutMillis
        let addresses = try PosixTransportFabric.resolve(host: host, port: port, passive: true)
        defer { freeaddrinfo(addresses) }
        var bound: (fd: Int32, port: UInt16)?
        var inUse = false
        var cursor: UnsafeMutablePointer<addrinfo>? = addresses
        while let info = cursor, bound == nil {
            cursor = info.pointee.ai_next
            let candidate = socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
            guard candidate >= 0 else { continue }
            var on: Int32 = 1
            let size = socklen_t(MemoryLayout<Int32>.size)
            setsockopt(candidate, SOL_SOCKET, SO_REUSEADDR, &on, size)
            if info.pointee.ai_family == AF_INET6 {
                var off: Int32 = 0  // 双栈：`::` 同时接 IPv4
                setsockopt(candidate, Int32(IPPROTO_IPV6), IPV6_V6ONLY, &off, size)
            }
            if bind(candidate, info.pointee.ai_addr, info.pointee.ai_addrlen) == 0, socketListen(candidate),
                let actual = Self.boundPort(candidate)
            {
                // 监听套接字设非阻塞：poll 报可读后连接又被对端重置时，accept 不会卡住。
                setNonBlocking(candidate, true)
                bound = (candidate, actual)
            } else {
                // bind 与 listen 都可能报「已被占用」（Linux 上两个套接字都开了地址复用时，是 listen 报）。
                if errno == EADDRINUSE { inUse = true }
                socketClose(candidate)
            }
        }
        guard let bound else { throw inUse ? TransportError.addressInUse : TransportError.refused }
        self.fd = bound.fd
        self.port = bound.port
        var wake: [Int32] = [-1, -1]
        if pipe(&wake) == 0 {
            setNonBlocking(wake[0], true)
            setNonBlocking(wake[1], true)
            self.wakeRead = wake[0]
            self.wakeWrite = wake[1]
        } else {
            self.wakeRead = -1
            self.wakeWrite = -1
        }
        self.connections = AsyncStream(unfolding: { [pending] in await pending.next() })
        Thread.detachNewThread { [self] in acceptLoop() }
    }

    /// 停止监听；返回时端口已释放（可立即重新绑定）。
    public func close() async {
        await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
            let alreadyFinished = lock.withLock { () -> Bool in
                let first = !closeRequested
                closeRequested = true
                if first, !finished, wakeWrite >= 0 {
                    var byte: UInt8 = 1
                    _ = write(wakeWrite, &byte, 1)
                }
                if finished { return true }
                closeWaiters.append(waiter)
                return false
            }
            if alreadyFinished { waiter.resume() }
        }
    }

    private func acceptLoop() {
        while !lock.withLock({ closeRequested }) {
            let ready: Int32
            if wakeRead >= 0 {
                var descriptors = [
                    pollfd(fd: fd, events: Int16(POLLIN), revents: 0),
                    pollfd(fd: wakeRead, events: Int16(POLLIN), revents: 0),
                ]
                ready = poll(&descriptors, 2, -1)
                if ready < 0, errno != EINTR { break }
                if ready > 0, descriptors[1].revents != 0 { break }
                guard ready > 0, descriptors[0].revents != 0 else { continue }
            } else {
                var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                ready = poll(&descriptor, 1, 100)
                if ready < 0, errno != EINTR { break }
                guard ready > 0 else { continue }
            }
            let client = accept(fd, nil, nil)
            guard client >= 0 else {
                // 只有监听套接字自己坏了才退出。别的错误都是一时的——尤其是描述符用光（EMFILE/ENFILE）：
                // 若就此退出，等描述符腾出来以后也再不会接新连接了。歇一下再试（poll 会立刻再报可读）。
                if errno == EBADF || errno == EINVAL || errno == ENOTSOCK { break }
                if errno != EINTR, errno != EAGAIN, errno != ECONNABORTED { usleep(50_000) }
                continue
            }
            let transport = PosixTransport(fd: client, sendTimeoutMillis: sendTimeoutMillis)
            if !pending.push(transport) { transport.closeNow() }
        }
        socketClose(fd)
        // 接进来了但没人取走的连接：没有人会再来取，由监听口关掉，对端不必干等。
        pending.finish().forEach { $0.closeNow() }
        let waiters = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            finished = true
            if wakeRead >= 0 { socketClose(wakeRead) }
            if wakeWrite >= 0 { socketClose(wakeWrite) }
            let list = closeWaiters
            closeWaiters = []
            return list
        }
        waiters.forEach { $0.resume() }
    }

    private static func boundPort(_ fd: Int32) -> UInt16? {
        var storage = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let result = withUnsafeMutablePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        guard result == 0 else { return nil }
        return withUnsafePointer(to: &storage) { pointer -> UInt16? in
            switch Int32(pointer.pointee.ss_family) {
            case AF_INET:
                return pointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                    UInt16(bigEndian: $0.pointee.sin_port)
                }
            case AF_INET6:
                return pointer.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
                    UInt16(bigEndian: $0.pointee.sin6_port)
                }
            default:
                return nil
            }
        }
    }
}
#endif
