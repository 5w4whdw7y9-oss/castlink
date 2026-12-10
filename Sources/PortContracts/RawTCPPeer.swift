#if canImport(Glibc) || canImport(Musl) || canImport(Darwin)
import Foundation

#if canImport(Glibc)
import Glibc
private let streamSocketType = Int32(SOCK_STREAM.rawValue)
private let sendFlags = Int32(MSG_NOSIGNAL)
private let descriptorLimit = __rlimit_resource_t(RLIMIT_NOFILE.rawValue)
#elseif canImport(Musl)
import Musl
private let streamSocketType = Int32(SOCK_STREAM)
private let sendFlags = Int32(MSG_NOSIGNAL)
private let descriptorLimit = RLIMIT_NOFILE
#else
import Darwin
private let streamSocketType = SOCK_STREAM
private let sendFlags: Int32 = 0  // Darwin 没有 MSG_NOSIGNAL，改用 SO_NOSIGPIPE 套接字选项
private let descriptorLimit = RLIMIT_NOFILE
#endif

/// 裸 BSD 套接字。传输契约拿它当「不配合的对端」（不读数据、带着未读数据直接关）和
/// 「独立于被测适配器的探针」（端口到底还接不接连接）。只管 IPv4。
enum RawTCPPeer {
    private static func address(_ host: String, _ port: UInt16) -> sockaddr_in {
        var address = sockaddr_in()
        #if canImport(Darwin)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr(host)
        return address
    }

    /// 连接；连不上返回 nil。给了 `from` 就先把本端绑在这个地址上（绑不上也返回 nil）。
    static func dial(
        host: String = "127.0.0.1", port: UInt16, timeoutMillis: Int32 = 2000, from source: String? = nil
    ) -> Int32? {
        let fd = socket(AF_INET, streamSocketType, 0)
        guard fd >= 0 else { return nil }
        if let source {
            var local = address(source, 0)
            let bound = withUnsafePointer(to: &local) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bound == 0 else {
                _ = close(fd)
                return nil
            }
        }
        #if canImport(Darwin)
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        #endif
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        var target = address(host, port)
        let result = withUnsafePointer(to: &target) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        var connected = result == 0
        if !connected, errno == EINPROGRESS {
            var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            if poll(&descriptor, 1, timeoutMillis) > 0 {
                var socketError: Int32 = 0
                var length = socklen_t(MemoryLayout<Int32>.size)
                getsockopt(fd, SOL_SOCKET, SO_ERROR, &socketError, &length)
                connected = socketError == 0
            }
        }
        guard connected else {
            _ = close(fd)
            return nil
        }
        _ = fcntl(fd, F_SETFL, flags)
        return fd
    }

    /// 关掉。有未读的入站数据时，系统发的是复位（RST）而不是正常结束。
    static func shut(_ fd: Int32) { _ = close(fd) }

    /// 只结束发送方向（发 FIN），仍然可以收：半关。
    static func finishSending(_ fd: Int32) { _ = shutdown(fd, Int32(SHUT_WR)) }

    /// 立刻复位连接（发 RST）并关掉：不管有没有未读数据。
    static func reset(_ fd: Int32) {
        var abort = linger(l_onoff: 1, l_linger: 0)
        setsockopt(fd, SOL_SOCKET, SO_LINGER, &abort, socklen_t(MemoryLayout<linger>.size))
        _ = close(fd)
    }

    /// 系统刚分配过、现在没人监听的回环端口。
    static func closedPort() -> UInt16? {
        let fd = socket(AF_INET, streamSocketType, 0)
        guard fd >= 0 else { return nil }
        defer { _ = close(fd) }
        var local = address("127.0.0.1", 0)
        let bound = withUnsafePointer(to: &local) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else { return nil }
        var actual = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &actual) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        guard named == 0 else { return nil }
        return UInt16(bigEndian: actual.sin_port)
    }

    /// 一个「不应答」的回环端口：监听但从不 accept，再用连接把它的等待队列塞满。队列满了以后系统直接丢弃
    /// 新来的连接请求，连接方既收不到应答也收不到拒绝——和连一台不在线的主机一样，只是不依赖外面的网络。
    /// 返回端口和要一直开着的描述符；塞了 `attempts` 条还塞不满（系统不这么处理）返回 nil。
    static func silentPort(attempts: Int = 64) -> (port: UInt16, held: [Int32])? {
        let fd = socket(AF_INET, streamSocketType, 0)
        guard fd >= 0 else { return nil }
        var local = address("127.0.0.1", 0)
        let bound = withUnsafePointer(to: &local) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        var actual = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &actual) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        // 队列长度给 1 而不是 0：macOS 把 0 当成系统上限（128）。
        guard bound == 0, named == 0, listen(fd, 1) == 0 else {
            _ = close(fd)
            return nil
        }
        let port = UInt16(bigEndian: actual.sin_port)
        var held = [fd]
        for _ in 0..<attempts {
            guard let filler = dial(port: port, timeoutMillis: 300) else { return (port, held) }
            held.append(filler)
        }
        held.forEach(shut)
        return nil
    }

    /// 本机能不能在 IPv6 回环地址上开套接字（容器里常常没有 IPv6）。
    static func hasIPv6Loopback() -> Bool {
        let fd = socket(AF_INET6, streamSocketType, 0)
        guard fd >= 0 else { return false }
        defer { _ = close(fd) }
        var local = sockaddr_in6()
        #if canImport(Darwin)
        local.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        #endif
        local.sin6_family = sa_family_t(AF_INET6)
        local.sin6_addr = in6addr_loopback
        return withUnsafePointer(to: &local) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) == 0
            }
        }
    }

    /// 等对端把连接结束（正常结束或复位都算）。`seconds` 内等到返回 true。阻塞调用。
    static func waitForClose(_ fd: Int32, seconds: Double) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        var scratch = [UInt8](repeating: 0, count: 4096)
        while Date() < deadline {
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, 100)
            if ready < 0, errno != EINTR { return true }
            guard ready > 0 else { continue }
            let count = recv(fd, &scratch, scratch.count, 0)
            if count == 0 { return true }
            if count < 0, errno != EAGAIN, errno != EWOULDBLOCK, errno != EINTR { return true }
        }
        return false
    }

    /// 本进程此刻打开着多少个文件描述符（只数前 4096 个编号）。
    static func openDescriptorCount() -> Int {
        (0..<Int32(4096)).reduce(0) { count, fd in fcntl(fd, F_GETFD) == -1 ? count : count + 1 }
    }

    /// 本进程最多能同时打开多少个描述符（软上限）；读不出来返回 nil。
    static func descriptorSoftLimit() -> Int? {
        var limit = rlimit()
        guard getrlimit(descriptorLimit, &limit) == 0 else { return nil }
        return limit.rlim_cur > rlim_t(Int32.max) ? Int(Int32.max) : Int(limit.rlim_cur)
    }

    /// 本进程此刻有多少个线程；读不出来返回 nil。
    static func threadCount() -> Int? {
        #if canImport(Darwin)
        var threads: thread_act_array_t?
        var count: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &threads, &count) == KERN_SUCCESS else { return nil }
        if let threads {
            let size = vm_size_t(Int(count) * MemoryLayout<thread_act_t>.stride)
            vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: threads)), size)
        }
        return Int(count)
        #else
        return (try? FileManager.default.contentsOfDirectory(atPath: "/proc/self/task"))?.count
        #endif
    }

    /// 占位用的描述符，加上被改动之前的上限。
    struct ExhaustedDescriptors {
        fileprivate var fillers: [Int32]
        fileprivate var original: rlimit
    }

    /// 让本进程再也开不出新的描述符：软上限压到「比现在用到的最大编号多几个」，再开 `/dev/null` 把空位填满。
    /// 做不到（读不了上限、填不满）返回 nil，并且已恢复原状。全程是同步的 libc 调用。
    static func exhaustDescriptors() -> ExhaustedDescriptors? {
        var original = rlimit()
        guard getrlimit(descriptorLimit, &original) == 0 else { return nil }
        let highest = (0..<Int32(4096)).last { fcntl($0, F_GETFD) != -1 } ?? 64
        var lowered = original
        lowered.rlim_cur = min(original.rlim_cur, rlim_t(highest) + 9)
        guard setrlimit(descriptorLimit, &lowered) == 0 else { return nil }
        var held = ExhaustedDescriptors(fillers: [], original: original)
        while held.fillers.count < 4096 {
            let filler = open("/dev/null", O_RDONLY)
            if filler < 0 {
                if errno == EMFILE { return held }
                break
            }
            held.fillers.append(filler)
        }
        release(held)
        return nil
    }

    /// 再把空位填满：别处关掉了描述符，「用光」的状态就漏了。返回这次补了几个。
    @discardableResult
    static func topUp(_ held: inout ExhaustedDescriptors) -> Int {
        var added = 0
        while held.fillers.count < 8192 {
            let filler = open("/dev/null", O_RDONLY)
            if filler < 0 { break }
            held.fillers.append(filler)
            added += 1
        }
        return added
    }

    /// 放掉占位的描述符，恢复原来的上限。
    static func release(_ held: ExhaustedDescriptors) {
        held.fillers.forEach { _ = close($0) }
        var original = held.original
        _ = setrlimit(descriptorLimit, &original)
    }

    /// 不停地发 16 KB 的块，直到发送失败或过了 `seconds`。返回多少秒后失败；一直没失败返回 nil。
    /// 阻塞调用，要放在自己的线程上。发送带 1 秒超时：对端既不读也不关时回到循环里看截止时间。
    static func sendUntilFailure(_ fd: Int32, seconds: Double) -> Double? {
        var timeout = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        let chunk = [UInt8](repeating: 0x42, count: 16 * 1024)
        let start = Date()
        while Date().timeIntervalSince(start) < seconds {
            let written = send(fd, chunk, chunk.count, sendFlags)
            if written > 0 {
                usleep(2000)
            } else if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR {
                continue
            } else {
                return Date().timeIntervalSince(start)
            }
        }
        return nil
    }
}
#endif
