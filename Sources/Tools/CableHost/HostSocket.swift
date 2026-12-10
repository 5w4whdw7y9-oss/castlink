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

/// 这个工具自己用的阻塞套接字：连本机的 Unix 套接字、在本机开一个 TCP 监听口、读、写完。
///
/// 这是开发机上跑的命令行工具，一条连接一两个线程，用阻塞调用最直白；App 里的网络走端口和适配器，不走这里。
enum HostSocket {
    struct Failure: Error, Equatable, CustomStringConvertible {
        var call: String
        var code: Int32

        var description: String { "\(call) 失败：\(String(cString: strerror(code)))（errno \(code)）" }
    }

    static func connectUnix(path: String) throws -> Int32 {
        var address = try unixAddress(path)
        let descriptor = try stream(family: AF_UNIX)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            let code = errno
            close(descriptor)
            throw Failure(call: "connect(\(path))", code: code)
        }
        return descriptor
    }

    static func listenUnix(path: String) throws -> Int32 {
        var address = try unixAddress(path)
        let descriptor = try stream(family: AF_UNIX)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0, listen(descriptor, 16) == 0 else {
            let code = errno
            close(descriptor)
            throw Failure(call: "bind / listen(\(path))", code: code)
        }
        return descriptor
    }

    /// 在本机开一个 TCP 监听口。`port` 为 0 时由系统挑，返回实际的端口。
    static func listenTCP(host: String, port: UInt16) throws -> (descriptor: Int32, port: UInt16) {
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &address.sin_addr) == 1 else {
            throw Failure(call: "监听地址 \(host) 不是 IPv4 地址", code: EINVAL)
        }
        let descriptor = try stream(family: AF_INET)
        var on: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        let size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, size) }
        }
        guard bound == 0, listen(descriptor, 16) == 0 else {
            let code = errno
            close(descriptor)
            throw Failure(call: "bind / listen(\(host):\(port))", code: code)
        }
        var actual = sockaddr_in()
        var length = size
        _ = withUnsafeMutablePointer(to: &actual) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) }
        }
        return (descriptor, UInt16(bigEndian: actual.sin_port))
    }

    static func connectTCP(host: String, port: UInt16) throws -> Int32 {
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &address.sin_addr) == 1 else {
            throw Failure(call: "地址 \(host) 不是 IPv4 地址", code: EINVAL)
        }
        let descriptor = try stream(family: AF_INET)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0 else {
            let code = errno
            close(descriptor)
            throw Failure(call: "connect(\(host):\(port))", code: code)
        }
        return descriptor
    }

    enum AcceptResult: Equatable {
        /// 接到一条已恢复阻塞的新连接。
        case accepted(Int32)
        /// 队列里暂时没有可接的连接（对端 RST 撤销或 `EAGAIN`）：回到 `poll` 继续等。
        case retry
        /// 文件描述符或内核缓冲暂时用尽：稍候再回 `poll`，不静默丢掉监听。
        case busy
        /// 监听口本身失效：退出接连接循环。
        case closed
    }

    static func setNonBlocking(_ descriptor: Int32, _ enabled: Bool) throws {
        let flags = fcntl(descriptor, F_GETFL, 0)
        guard flags >= 0 else { throw Failure(call: "fcntl(F_GETFL)", code: errno) }
        let updated = enabled ? (flags | O_NONBLOCK) : (flags & ~O_NONBLOCK)
        guard fcntl(descriptor, F_SETFL, updated) == 0 else {
            throw Failure(call: "fcntl(F_SETFL)", code: errno)
        }
    }

    /// 接一条进来的连接（阻塞监听口用）。监听口被关掉时返回 nil。
    static func acceptOne(_ listener: Int32) -> Int32? {
        while true {
            let descriptor = accept(listener, nil, nil)
            if descriptor >= 0 {
                quiet(descriptor)
                return descriptor
            }
            let code = errno
            if code == EINTR || code == ECONNABORTED { continue }
            return nil
        }
    }

    /// 在非阻塞监听口上试接一条连接，绝不阻塞在 `accept` 里。
    static func acceptNonBlocking(_ listener: Int32) -> AcceptResult {
        while true {
            let descriptor = accept(listener, nil, nil)
            if descriptor >= 0 {
                // macOS 上新接出的套接字可能继承监听口的 O_NONBLOCK，显式恢复为阻塞。
                try? setNonBlocking(descriptor, false)
                quiet(descriptor)
                return .accepted(descriptor)
            }
            let code = errno
            if code == EINTR { continue }
            return classifyAcceptError(code)
        }
    }

    static func classifyAcceptError(_ code: Int32) -> AcceptResult {
        switch code {
        case EAGAIN, EWOULDBLOCK, ECONNABORTED, EPROTO:
            return .retry
        case EMFILE, ENFILE, ENOBUFS, ENOMEM:
            return .busy
        default:
            return .closed
        }
    }

    /// 读一次。返回空表示对面已经关了它的写方向。
    static func read(_ descriptor: Int32, upTo count: Int = 64 * 1024) throws -> Data {
        var buffer = [UInt8](repeating: 0, count: count)
        while true {
            let got = recv(descriptor, &buffer, count, 0)
            if got >= 0 { return Data(buffer.prefix(got)) }
            let code = errno
            if code == EINTR { continue }
            throw Failure(call: "recv", code: code)
        }
    }

    static func writeAll(_ descriptor: Int32, _ data: Data) throws {
        try writeAll(data) { pointer, count in
            send(descriptor, pointer, count, sendFlags)
        }
    }

    static func writeAll(_ data: Data, write: (UnsafeRawPointer, Int) -> Int) throws {
        var sent = 0
        let bytes = [UInt8](data)
        while sent < bytes.count {
            let wrote = bytes[sent...].withUnsafeBytes { buffer in
                guard let base = buffer.baseAddress else { return 0 }
                return write(base, buffer.count)
            }
            if wrote > 0 {
                sent += wrote
            } else if wrote == 0 {
                throw Failure(call: "send", code: EPIPE)
            } else {
                let code = errno
                if code != EINTR { throw Failure(call: "send", code: code) }
            }
        }
    }

    /// 读操作最多等这么久（0 = 一直等）。到点时 `read` 抛 `EAGAIN` / `EWOULDBLOCK`。
    static func setReceiveTimeout(_ descriptor: Int32, seconds: Double) {
        var time = timeval()
        time.tv_sec = Int(seconds)
        time.tv_usec = .init((seconds - Double(Int(seconds))) * 1_000_000)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &time, socklen_t(MemoryLayout<timeval>.size))
    }

    static func isTimeout(_ error: any Error) -> Bool {
        guard let failure = error as? Failure else { return false }
        return failure.code == EAGAIN || failure.code == EWOULDBLOCK
    }

    static func closeWriting(_ descriptor: Int32) { shutdown(descriptor, Int32(SHUT_WR)) }

    /// 两个方向都断掉，让卡在读写里的线程醒过来；描述符本身不关（由拥有它的那一方关，只关一次）。
    static func interrupt(_ descriptor: Int32) { shutdown(descriptor, Int32(SHUT_RDWR)) }

    static func closeDescriptor(_ descriptor: Int32) { close(descriptor) }

    private static func stream(family: Int32) throws -> Int32 {
        let descriptor = socket(family, streamSocketType, 0)
        guard descriptor >= 0 else { throw Failure(call: "socket", code: errno) }
        quiet(descriptor)
        return descriptor
    }

    /// 对面先关了再去写，要的是一个错误，不是让整个进程收到 SIGPIPE。
    private static func quiet(_ descriptor: Int32) {
        #if canImport(Darwin)
        var on: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        #endif
    }

    private static func unixAddress(_ path: String) throws -> sockaddr_un {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            throw Failure(call: "Unix 套接字路径太长（\(bytes.count) 字节）", code: ENAMETOOLONG)
        }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        return address
    }
}
