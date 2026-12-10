#if canImport(Glibc)
import CastLinkPorts
import Foundation
import Glibc
import PosixNetworking
import XCTest

/// 进程的文件描述符用光时 `accept` 会失败（EMFILE）。这是一时性的——描述符腾出来以后，
/// 监听口必须照常接新连接。旧实现把它当成致命错误：退出接受循环、关掉监听套接字，此后再也连不上。
final class PosixListenerResilienceTests: XCTestCase {
    private struct SetupFailed: Error {
        let what: String
    }

    /// 接受循环等到的第一条连接（或「监听流已经结束」）。
    private final class AcceptOutcome: @unchecked Sendable {
        private let lock = NSLock()
        private var result: Bool?

        func set(_ accepted: Bool) { lock.withLock { result = accepted } }
        var value: Bool? { lock.withLock { result } }
    }

    /// 把进程的描述符占满，只留一个空位给客户端套接字；连上后监听线程的 `accept` 只会得到 EMFILE。
    /// 停留片刻（够它失败好几轮），然后放掉占位的描述符、恢复上限，返回客户端套接字。
    ///
    /// 整段是同步的 libc 调用：描述符用光期间不能让别的代码去开新描述符。
    private func connectWhileDescriptorsAreExhausted(port: UInt16) throws -> Int32 {
        let resource = __rlimit_resource_t(RLIMIT_NOFILE.rawValue)
        var original = rlimit()
        guard getrlimit(resource, &original) == 0 else { throw SetupFailed(what: "getrlimit") }
        defer { _ = setrlimit(resource, &original) }

        // 把软上限压到「比现在用到的最大描述符多几个」，占满就只需要开几个。
        let inUse = try FileManager.default.contentsOfDirectory(atPath: "/proc/self/fd").compactMap {
            Int($0)
        }
        var lowered = original
        lowered.rlim_cur = min(original.rlim_cur, rlim_t((inUse.max() ?? 64) + 9))
        guard setrlimit(resource, &lowered) == 0 else { throw SetupFailed(what: "setrlimit") }

        var fillers: [Int32] = []
        defer { fillers.forEach { _ = Glibc.close($0) } }
        var exhausted = false
        while fillers.count < 4096 {
            let filler = open("/dev/null", O_RDONLY)
            if filler < 0 {
                exhausted = errno == EMFILE
                break
            }
            fillers.append(filler)
        }
        guard exhausted, let spare = fillers.popLast() else { throw SetupFailed(what: "没能把描述符占满") }
        _ = Glibc.close(spare)

        let client = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        guard client >= 0 else { throw SetupFailed(what: "客户端 socket") }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Glibc.connect(client, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else {
            _ = Glibc.close(client)
            throw SetupFailed(what: "客户端 connect")
        }
        usleep(400_000)
        return client
    }

    func testListenerKeepsAcceptingAfterDescriptorsRunOut() async throws {
        // 描述符用光的那一会儿，进程里谁去开描述符都会失败，而有的地方失败了直接让进程崩掉：主线程头一次跑
        // RunLoop 时，libdispatch 要给主队列建一个 eventfd，建不出来就 DISPATCH_CLIENT_CRASH（信号 4）。
        // XCTest 在主线程上等 async 用例结束；这条用例要是进程里第一条 async 用例（单独跑时就是），主线程头一次
        // 跑 RunLoop 可能正好落在描述符用光的时候——机器忙时 61 轮里崩过 3 轮，三次都是这个调用栈。
        // 所以先到主线程上走一趟、再睡一下：那些只建一次的描述符（主队列的 eventfd、定时器的 timerfd）都已经建好。
        await MainActor.run {}
        try await Task.sleep(nanoseconds: 1_000_000)

        let listener = try PosixTransportFabric().listen(on: TransportEndpoint("127.0.0.1:0"))
        let client = try connectWhileDescriptorsAreExhausted(port: listener.port)
        defer { _ = Glibc.close(client) }

        // 描述符已经腾出来：那条在排队的连接应当被接受。
        let outcome = AcceptOutcome()
        Task {
            var accepted = false
            for await transport in listener.connections {
                accepted = true
                await transport.close()
                break
            }
            outcome.set(accepted)
        }
        let deadline = Date().addingTimeInterval(10)
        while outcome.value == nil, Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(outcome.value, true, "描述符用光只是一时的：腾出来以后监听口必须照常接新连接")
        await listener.close()
    }
}
#endif
