#if canImport(Glibc) || canImport(Musl) || canImport(Darwin)
import CastLinkPorts
import Foundation

#if canImport(Glibc)
import Glibc
private let datagramSocketType = Int32(SOCK_DGRAM.rawValue)
#elseif canImport(Musl)
import Musl
private let datagramSocketType = Int32(SOCK_DGRAM)
#else
import Darwin
private let datagramSocketType = SOCK_DGRAM
#endif

// 下面的类型里有同名方法（bind/close），libc 的同名函数在文件作用域包一层再用。
private func closeDescriptor(_ fd: Int32) { _ = close(fd) }
private func socketBind(_ fd: Int32, _ address: UnsafePointer<sockaddr>?, _ length: socklen_t) -> Int32 {
    bind(fd, address, length)
}

private func ipv4Address(port: UInt16) -> sockaddr_in {
    var address = sockaddr_in()
    #if canImport(Darwin)
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    #endif
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = port.bigEndian
    return address  // sin_addr 留 0 = INADDR_ANY：全部 IPv4 网卡
}

/// 数据报端口的真实实现：BSD UDP 套接字（IPv4），Linux 与 Apple 平台通用。
public struct PosixDatagramFabric: DatagramFabric {
    public init() {}

    public func bind(port: UInt16, options: DatagramOptions) throws -> any DatagramSocket {
        let fd = socket(AF_INET, datagramSocketType, 0)
        guard fd >= 0 else { throw DatagramError.sendFailed("socket: errno \(errno)") }
        if options.allowBroadcast {
            var on: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &on, socklen_t(MemoryLayout<Int32>.size))
        }
        if let bytes = options.receiveBufferBytes, bytes > 0 {
            var size = Int32(clamping: bytes)
            setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &size, socklen_t(MemoryLayout<Int32>.size))
        }
        var address = ipv4Address(port: port)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                socketBind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else {
            let failure = errno
            closeDescriptor(fd)
            throw failure == EADDRINUSE
                ? DatagramError.addressInUse : DatagramError.sendFailed("bind: errno \(failure)")
        }
        var actual = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &actual) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        var wake: [Int32] = [0, 0]
        guard named == 0, pipe(&wake) == 0 else {
            let failure = errno
            closeDescriptor(fd)
            throw DatagramError.sendFailed("getsockname/pipe: errno \(failure)")
        }
        return PosixDatagramSocket(
            fd: fd, wakeRead: wake[0], wakeWrite: wake[1], localPort: UInt16(bigEndian: actual.sin_port))
    }
}

/// 一个 UDP 套接字。接收在一条专用线程上做：同时等套接字和一根「叫醒管道」，
/// 关闭时往管道里写一个字节，线程醒来、关掉描述符、再报告「已关」——所以 `close()` 返回时端口确已释放。
/// 发送与关描述符走同一把锁：描述符号被系统挪给别的套接字之后，绝不会再有数据从这里发出去。
private final class PosixDatagramSocket: DatagramSocket, @unchecked Sendable {
    let localPort: UInt16
    let incoming: AsyncStream<DatagramPacket>
    private let fd: Int32
    private let wakeWrite: Int32
    private let lock = NSLock()
    private var closing = false
    private var finished = false
    private var closeWaiters: [CheckedContinuation<Void, Never>] = []

    init(fd: Int32, wakeRead: Int32, wakeWrite: Int32, localPort: UInt16) {
        self.fd = fd
        self.wakeWrite = wakeWrite
        self.localPort = localPort
        var made: AsyncStream<DatagramPacket>.Continuation!
        incoming = AsyncStream { made = $0 }
        let continuation = made!
        let thread = Thread { [weak self] in
            Self.receiveLoop(fd: fd, wakeRead: wakeRead, continuation: continuation)
            if let self {
                self.releaseDescriptors(wakeRead: wakeRead)
            } else {
                [fd, wakeRead, wakeWrite].forEach(closeDescriptor)
            }
            continuation.finish()
        }
        thread.name = "castlink.udp.\(localPort)"
        thread.start()
    }

    deinit {
        // 没人显式关就被丢弃：照样叫醒接收线程，让它把描述符关掉。
        requestClose()
    }

    func send(_ data: Data, to destination: DatagramEndpoint) async throws {
        var address = ipv4Address(port: destination.port)
        guard inet_pton(AF_INET, destination.host, &address.sin_addr) == 1 else {
            throw DatagramError.invalidEndpoint(destination.host)
        }
        let failure: Int32? = try lock.withLock {
            guard !closing else { throw DatagramError.closed }
            let sent = data.withUnsafeBytes { bytes in
                withUnsafePointer(to: &address) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        sendto(
                            fd, bytes.baseAddress, bytes.count, 0, $0,
                            socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
            return sent < 0 ? errno : nil
        }
        guard let failure else { return }
        if failure == EACCES || failure == EPERM { throw DatagramError.permissionDenied }
        throw DatagramError.sendFailed("sendto: errno \(failure)")
    }

    func close() async {
        requestClose()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let alreadyDone = lock.withLock {
                if finished { return true }
                closeWaiters.append(continuation)
                return false
            }
            if alreadyDone { continuation.resume() }
        }
    }

    private func requestClose() {
        // 在锁里写叫醒管道：接收线程关描述符也在这把锁里，所以这里写的一定还是自己那根管道。
        lock.withLock {
            guard !closing else { return }
            closing = true
            var byte: UInt8 = 1
            _ = write(wakeWrite, &byte, 1)
        }
    }

    /// 接收线程退出时调用：关掉描述符（端口就此释放），再放行等在 `close()` 里的人。
    private func releaseDescriptors(wakeRead: Int32) {
        let waiters: [CheckedContinuation<Void, Never>] = lock.withLock {
            closing = true
            [fd, wakeRead, wakeWrite].forEach(closeDescriptor)
            finished = true
            defer { closeWaiters.removeAll() }
            return closeWaiters
        }
        waiters.forEach { $0.resume() }
    }

    private static func receiveLoop(
        fd: Int32, wakeRead: Int32, continuation: AsyncStream<DatagramPacket>.Continuation
    ) {
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            var descriptors = [
                pollfd(fd: fd, events: Int16(POLLIN), revents: 0),
                pollfd(fd: wakeRead, events: Int16(POLLIN), revents: 0),
            ]
            let ready = poll(&descriptors, 2, -1)
            if ready < 0 {
                if errno == EINTR { continue }
                return
            }
            if descriptors[1].revents != 0 || descriptors[0].revents & Int16(POLLNVAL) != 0 { return }
            guard descriptors[0].revents & Int16(POLLIN) != 0 else {
                // 套接字上挂着一个异步错误（比如上一次发送引来的「端口不可达」）：读出来清掉，继续收。
                var pending: Int32 = 0
                var size = socklen_t(MemoryLayout<Int32>.size)
                if getsockopt(fd, SOL_SOCKET, SO_ERROR, &pending, &size) != 0 { return }
                continue
            }
            var source = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let count = withUnsafeMutablePointer(to: &source) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    recvfrom(fd, &buffer, buffer.count, 0, $0, &length)
                }
            }
            guard count >= 0 else {
                // 只有描述符本身坏了才收工；其余错误（被信号打断、对端不可达……）都是这一次的事。
                if errno == EBADF || errno == ENOTSOCK || errno == EFAULT || errno == EINVAL { return }
                continue
            }
            var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &source.sin_addr, &text, socklen_t(INET_ADDRSTRLEN)) != nil else {
                continue
            }
            let host = String(decoding: text.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            continuation.yield(
                DatagramPacket(
                    data: Data(buffer[0..<count]),
                    from: DatagramEndpoint(host: host, port: UInt16(bigEndian: source.sin_port))))
        }
    }
}
#endif
