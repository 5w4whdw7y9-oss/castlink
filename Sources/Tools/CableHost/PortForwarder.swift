import Foundation

#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#else
import Darwin
#endif

/// 把设备上的一个端口转发成本机的一个 TCP 端口：每进来一条连接，就经复用服务开一条通到设备端口的隧道，
/// 两头原样对传，哪一头先关就把另一头也关掉。
public final class PortForwarder: @unchecked Sendable {
    public enum End: Equatable, Sendable {
        /// 连本机端口的那一方先关的。
        case local
        /// 设备那一头先关的。
        case device
        case failure(String)
        /// 转发被停掉。
        case stopped
    }

    public enum Event: Equatable, Sendable {
        case opened(connection: Int)
        /// 隧道没开成（设备上那个口没人监听、设备拔了、服务不在……），进来的那条连接随即被关掉。
        case notOpened(connection: Int, reason: String)
        case closed(connection: Int, toDevice: Int, fromDevice: Int, endedBy: End)
    }

    private let client: UsbmuxClient
    private let deviceID: Int
    private let devicePort: UInt16
    private let report: @Sendable (Event) -> Void

    private let lock = NSLock()
    private var listener: Int32 = -1
    private var wake: (read: Int32, write: Int32) = (-1, -1)
    private var stopping = false
    private var nextConnection = 1
    private var active: [Int: (local: Int32, tunnel: Int32)] = [:]
    private let acceptLoopEnded = DispatchSemaphore(value: 0)
    private let connections = DispatchGroup()
    /// 测试用竞态缝：仅在包内测试可见，生产代码为 nil。读的是转发的线程，装的是用例所在的线程，而且用例是在
    /// 转发已经起来之后才装的——所以读写都经过锁（原来是裸的属性，线程检查器报过数据竞争）。
    var beforeAcceptForTesting: (@Sendable (Int32) -> Void)? {
        get { lock.withLock { beforeAcceptHook } }
        set { lock.withLock { beforeAcceptHook = newValue } }
    }
    var beforeInterruptForTesting: (@Sendable () -> Void)? {
        get { lock.withLock { beforeInterruptHook } }
        set { lock.withLock { beforeInterruptHook = newValue } }
    }
    private var beforeAcceptHook: (@Sendable (Int32) -> Void)?
    private var beforeInterruptHook: (@Sendable () -> Void)?

    public init(
        client: UsbmuxClient, deviceID: Int, devicePort: UInt16,
        report: @escaping @Sendable (Event) -> Void = { _ in }
    ) {
        self.client = client
        self.deviceID = deviceID
        self.devicePort = devicePort
        self.report = report
    }

    /// 开始监听。`localPort` 为 0 时由系统挑；返回实际的端口。只能调一次。
    @discardableResult
    public func start(bindHost: String = "127.0.0.1", localPort: UInt16) throws -> UInt16 {
        let bound = try HostSocket.listenTCP(host: bindHost, port: localPort)
        do {
            try HostSocket.setNonBlocking(bound.descriptor, true)
        } catch {
            HostSocket.closeDescriptor(bound.descriptor)
            throw error
        }
        var ends: [Int32] = [0, 0]
        guard pipe(&ends) == 0 else {
            let code = errno
            HostSocket.closeDescriptor(bound.descriptor)
            throw HostSocket.Failure(call: "pipe", code: code)
        }
        let accepting = bound.descriptor
        let wakeRead = ends[0]
        lock.withLock {
            self.listener = accepting
            self.wake = (ends[0], ends[1])
        }
        Thread.detachNewThread { [self] in
            acceptLoop(listener: accepting, wake: wakeRead)
            acceptLoopEnded.signal()
        }
        return bound.port
    }

    /// 停止监听，断开在途的连接，等它们都收尾了再返回。可以重复调。
    public func stop() {
        let (wasRunning, wakeWrite) = lock.withLock { () -> (Bool, Int32) in
            let running = listener >= 0 && !stopping
            stopping = true
            return (running, wake.write)
        }
        guard wasRunning else { return }
        var byte: UInt8 = 1
        _ = write(wakeWrite, &byte, 1)
        acceptLoopEnded.wait()
        beforeInterruptForTesting?()
        // 必须在锁内对仍在 active 中的描述符调 shutdown：`serve` 总是先在锁内删表再锁外 close，
        // 这样保证绝不会对已关闭并被同进程复用的描述符调 shutdown。
        lock.withLock {
            for (local, tunnel) in active.values {
                HostSocket.interrupt(local)
                HostSocket.interrupt(tunnel)
            }
        }
        connections.wait()
        lock.withLock {
            HostSocket.closeDescriptor(listener)
            HostSocket.closeDescriptor(wake.read)
            HostSocket.closeDescriptor(wake.write)
            listener = -1
            wake = (-1, -1)
        }
    }

    private func acceptLoop(listener: Int32, wake: Int32) {
        while true {
            var watched = [
                pollfd(fd: listener, events: Int16(POLLIN), revents: 0),
                pollfd(fd: wake, events: Int16(POLLIN), revents: 0),
            ]
            let ready = poll(&watched, 2, -1)
            if ready < 0 && errno == EINTR { continue }
            if ready < 0 || watched[1].revents != 0 { return }
            guard watched[0].revents != 0 else { continue }
            beforeAcceptForTesting?(listener)
            let local: Int32
            switch HostSocket.acceptNonBlocking(listener) {
            case .accepted(let descriptor):
                local = descriptor
            case .retry:
                continue
            case .busy:
                var wakeOnly = pollfd(fd: wake, events: Int16(POLLIN), revents: 0)
                let waited = poll(&wakeOnly, 1, 50)
                if waited > 0 && wakeOnly.revents != 0 { return }
                continue
            case .closed:
                return
            }
            let number: Int? = lock.withLock {
                guard !stopping else { return nil }
                defer { nextConnection += 1 }
                return nextConnection
            }
            guard let number else {
                HostSocket.closeDescriptor(local)
                return
            }
            connections.enter()
            Thread.detachNewThread { [self] in
                serve(local: local, number: number)
                connections.leave()
            }
        }
    }

    private func serve(local: Int32, number: Int) {
        let tunnel: UsbmuxClient.Tunnel
        do {
            tunnel = try client.openTunnel(deviceID: deviceID, port: devicePort)
        } catch {
            HostSocket.closeDescriptor(local)
            report(.notOpened(connection: number, reason: "\(error)"))
            return
        }
        let admitted = lock.withLock { () -> Bool in
            guard !stopping else { return false }
            active[number] = (local, tunnel.descriptor)
            return true
        }
        guard admitted else {
            HostSocket.closeDescriptor(local)
            HostSocket.closeDescriptor(tunnel.descriptor)
            report(.notOpened(connection: number, reason: "转发已经停了"))
            return
        }
        report(.opened(connection: number))

        let outcome = Outcome()
        let deviceSideDone = DispatchSemaphore(value: 0)
        let descriptor = tunnel.descriptor
        let early = tunnel.early
        Thread.detachNewThread {
            Self.pump(from: descriptor, to: local, first: early, side: .device, outcome: outcome)
            deviceSideDone.signal()
        }
        Self.pump(from: local, to: descriptor, first: Data(), side: .local, outcome: outcome)
        deviceSideDone.wait()

        let stopped = lock.withLock { () -> Bool in
            active[number] = nil
            return stopping
        }
        HostSocket.closeDescriptor(local)
        HostSocket.closeDescriptor(descriptor)
        let result = outcome.result()
        report(
            .closed(
                connection: number, toDevice: result.toDevice, fromDevice: result.fromDevice,
                endedBy: stopped ? .stopped : result.endedBy))
    }

    /// 一个方向：读到什么写什么，直到读的那一头关了。
    ///
    /// 两头的收尾不对称：连本机端口的那一方不再发了，只把隧道的写方向关掉，设备那头还在路上的数据照样送回来，
    /// 等隧道自己结束；隧道结束了（设备关了、拔了、服务断了），这条连接就整个结束——隧道没有「只关一半」的状态可传。
    /// （复用服务收到「写方向关了」之后怎么对待设备上那条连接，没有在真设备上看过。）
    private static func pump(from: Int32, to: Int32, first: Data, side: End, outcome: Outcome) {
        do {
            if !first.isEmpty {
                try HostSocket.writeAll(to, first)
                outcome.moved(first.count, readFrom: side)
            }
            while true {
                let chunk = try HostSocket.read(from)
                if chunk.isEmpty { break }
                try HostSocket.writeAll(to, chunk)
                outcome.moved(chunk.count, readFrom: side)
            }
            outcome.ended(by: side)
            if side == .local {
                HostSocket.closeWriting(to)
                return
            }
        } catch {
            outcome.ended(by: .failure("\(error)"))
        }
        HostSocket.interrupt(to)
        HostSocket.interrupt(from)
    }

    private final class Outcome: @unchecked Sendable {
        private let lock = NSLock()
        private var toDevice = 0
        private var fromDevice = 0
        private var endedBy: End?

        func moved(_ count: Int, readFrom side: End) {
            lock.withLock {
                if side == .local { toDevice += count } else { fromDevice += count }
            }
        }

        /// 只记第一个：后收尾的那个方向是被前一个带着断开的，不是原因。
        func ended(by end: End) {
            lock.withLock { if endedBy == nil { endedBy = end } }
        }

        func result() -> (toDevice: Int, fromDevice: Int, endedBy: End) {
            lock.withLock { (toDevice, fromDevice, endedBy ?? .failure("两个方向都没有记下结束原因")) }
        }
    }
}
