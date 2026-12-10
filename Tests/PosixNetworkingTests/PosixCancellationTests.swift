import CastLinkPorts
import Foundation
import PosixNetworking
import XCTest

#if canImport(Glibc)
import Glibc
private let streamType = Int32(SOCK_STREAM.rawValue)
#else
import Darwin
private let streamType = SOCK_STREAM
#endif

/// BSD socket 适配器对「任务被取消」的处理里，契约管不到的两个分支。
///
/// 契约（`TransportContract`）验的是：取消之后挂起的 connect / send 很快返回、连接随之作废。这里验的是适配器
/// 自己多做的两件事：
/// - 被取消的 send 如果一个字节都还没写（排在别的 send 后面），它悄悄退出，连接照常能用；
/// - 从已经被取消的任务里发的消息，写得动就照常发出去（收尾时发的最后一条消息不因此丢掉）。
final class PosixCancellationTests: XCTestCase {
    /// 搭台子的那一步没成（建不出套接字、连不上本机刚开的口、监听器没给出连接）。抛它是让用例**失败**：
    /// 早先这几处抛的是 `XCTSkip`，监听器坏了的话用例全变成「跳过」，门禁照样是 0 败。
    private struct SetupFailed: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    /// 时限都很长：这里不想让适配器自己的超时掺进来。
    private let fabric = PosixTransportFabric(connectTimeoutMillis: 30_000, sendTimeoutMillis: 30_000)

    /// 连到本机某端口的裸套接字；默认不读，所以能把对面的 send 卡住。
    private static func rawClient(port: UInt16) throws -> Int32 {
        let fd = socket(AF_INET, streamType, 0)
        guard fd >= 0 else { throw SetupFailed("建不出套接字") }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let status = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard status == 0 else {
            close(fd)
            throw SetupFailed("裸套接字连不上本机端口 \(port)")
        }
        return fd
    }

    /// 从裸套接字读，直到连续 `quietMillis` 毫秒没有新数据。返回读到的全部字节。
    private static func drain(_ fd: Int32, quietMillis: Int32) -> [UInt8] {
        var received: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 256 * 1024)
        while true {
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&descriptor, 1, quietMillis) > 0 else { return received }
            let count = recv(fd, &buffer, buffer.count, 0)
            guard count > 0 else { return received }
            received.append(contentsOf: buffer[0..<count])
        }
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        private var stamp = Date()
        var value: Int { lock.withLock { count } }
        var lastChange: Date { lock.withLock { stamp } }
        func increment() {
            lock.withLock {
                count += 1
                stamp = Date()
            }
        }
    }

    private static func accept(_ listener: any TransportListener) async throws -> any Transport {
        for await connection in listener.connections { return connection }
        throw SetupFailed("监听器没有给出连接")
    }

    /// 排在一个卡住的 send 后面、还一个字节都没写的 send 被取消：它在 1 秒内以 `CancellationError` 退出，
    /// 前面那个 send 和连接都不受影响——对端最后收到的是前面那些消息的完整字节，没有混进被取消的那条。
    func testCancelledQueuedSendLeavesTheConnectionUsable() async throws {
        let listener = try fabric.listen(on: TransportEndpoint("127.0.0.1:0"))
        let peer = try Self.rawClient(port: listener.port)
        defer { close(peer) }
        let server = try await Self.accept(listener)

        // 甲：一块一块地发 0x11，直到卡住；一共发 `planned` 块，卡住的那一块在对端开始读之后会发完。
        let chunk = Data(repeating: 0x11, count: 256 * 1024)
        let planned = 40
        let sent = Counter()
        let first = Task {
            for _ in 0..<planned {
                try await server.send(chunk)
                sent.increment()
            }
        }
        let stallDeadline = Date().addingTimeInterval(10)
        while Date().timeIntervalSince(sent.lastChange) < 0.4, Date() < stallDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertLessThan(sent.value, planned, "对端不读，\(planned) 块却全发完了：没有卡住，这个用例验不了")

        // 乙：排在甲后面的一条 0x99，然后取消它。
        let second = Task { try await server.send(Data(repeating: 0x99, count: 4096)) }
        try await Task.sleep(nanoseconds: 100_000_000)
        let cancelledAt = Date()
        second.cancel()
        let outcome = await second.result
        let took = Date().timeIntervalSince(cancelledAt)
        XCTAssertLessThan(took, 1, "排队中的 send 被取消后 \(took) 秒才返回")
        switch outcome {
        case .success:
            XCTFail("被取消的 send 居然成功了（它前面还卡着一条）")
        case .failure(let error):
            XCTAssertTrue(error is CancellationError, "一个字节都没写就被取消，应抛 CancellationError，实际 \(error)")
        }

        // 对端开始读：甲发完全部 `planned` 块，连接还能再发。
        // 写类型名而不写 `Self`：Swift 6.3 的隔离检查在这里遇到 `Self` 会报「不认识的写法」而编不过。
        let reader = Task.detached { PosixCancellationTests.drain(peer, quietMillis: 1500) }
        try await first.value
        try await server.send(Data([0x42]))
        let received = await reader.value
        XCTAssertEqual(received.count, planned * chunk.count + 1, "对端收到的字节数不对")
        XCTAssertEqual(received.filter { $0 == 0x99 }.count, 0, "被取消的那条消息有字节漏了出去")
        XCTAssertEqual(received.last, 0x42)
        await server.close()
        await listener.close()
    }

    /// 任务已经被取消，再从里面发一条小消息（收尾时的「再见」）：写得动，照常送达。
    func testSendFromAnAlreadyCancelledTaskStillGoesOut() async throws {
        let listener = try fabric.listen(on: TransportEndpoint("127.0.0.1:0"))
        let peer = try Self.rawClient(port: listener.port)
        defer { close(peer) }
        let server = try await Self.accept(listener)
        for round in 0..<20 {
            let message = Data("bye-\(round);".utf8)
            let task = Task { () -> String in
                while !Task.isCancelled { await Task.yield() }
                do {
                    try await server.send(message)
                    return "sent"
                } catch {
                    return "\(error)"
                }
            }
            task.cancel()
            let outcome = await task.value
            XCTAssertEqual(outcome, "sent", "第 \(round) 轮：已取消的任务里发的消息应当照常发出")
        }
        let received = String(decoding: Self.drain(peer, quietMillis: 500), as: UTF8.self)
        XCTAssertEqual(received, (0..<20).map { "bye-\($0);" }.joined())
        await server.close()
        await listener.close()
    }

    /// 已经被取消的任务去 connect 一个连得上的地址：不连，当场抛 `CancellationError`，也不留下连接。
    func testConnectFromAnAlreadyCancelledTaskDoesNotConnect() async throws {
        let listener = try fabric.listen(on: TransportEndpoint("127.0.0.1:0"))
        let port = listener.port
        let accepted = Counter()
        let accepting = Task {
            for await connection in listener.connections {
                accepted.increment()
                await connection.close()
            }
        }
        for round in 0..<20 {
            let fabric = self.fabric
            let task = Task { () -> String in
                while !Task.isCancelled { await Task.yield() }
                do {
                    let transport = try await fabric.connect(to: TransportEndpoint("127.0.0.1:\(port)"))
                    await transport.close()
                    return "connected"
                } catch is CancellationError {
                    return "cancelled"
                } catch {
                    return "\(error)"
                }
            }
            task.cancel()
            let outcome = await task.value
            XCTAssertEqual(outcome, "cancelled", "第 \(round) 轮")
        }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(accepted.value, 0, "已取消的任务不该真的连上去")
        await listener.close()
        accepting.cancel()
    }
}
