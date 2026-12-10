import BrowserReceiver
import CastLinkCore
import CastLinkPorts
import Foundation
import PosixNetworking
import Simulation
import SystemRuntime
import WebSocketCodec
import XCTest

#if canImport(Glibc)
import Glibc
#endif

/// 真实 BSD socket 适配器：全部走回环口上的真 TCP（不是内存仿真）。
final class PosixTransportTests: XCTestCase {
    struct Timeout: Error {}

    /// 限时执行；超时即失败并取消，绝不挂死测试进程。
    /// 限时：超时即失败。超时后取消操作但**不等它结束**——用任务组的话，任务组退出前会等所有子任务，
    /// 被限时的操作若不响应取消（等一个没人恢复的 continuation），测试进程就跟着挂死。
    static func withTimeout<T: Sendable>(
        _ what: String, seconds: Double = 30, file: StaticString = #filePath, line: UInt = #line,
        _ work: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let race = TimeoutRace<T>()
        let worker = Task {
            do {
                race.finish(.success(try await work()))
            } catch {
                race.finish(.failure(error))
            }
        }
        let timer = Task {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            if !Task.isCancelled { race.finish(nil) }
        }
        let outcome = await race.wait()
        timer.cancel()
        guard let outcome else {
            worker.cancel()
            XCTFail("超时（\(Int(seconds))s）：\(what)", file: file, line: line)
            throw Timeout()
        }
        return try outcome.get()
    }

    /// 读满 `count` 字节。
    static func read(_ transport: any Transport, count: Int) async throws -> Data {
        try await withTimeout("读满 \(count) 字节") {
            var received = Data()
            for await chunk in transport.incoming {
                received.append(chunk)
                if received.count >= count { break }
            }
            return received
        }
    }

    /// 读到对端关闭为止。
    static func readToEnd(_ transport: any Transport) async throws -> Data {
        try await withTimeout("读到对端关闭") {
            var received = Data()
            for await chunk in transport.incoming { received.append(chunk) }
            return received
        }
    }

    /// 在回环口监听一个系统分配的端口，并接受第一条连接。
    private func loopbackPair() async throws -> (
        client: any Transport, server: any Transport, listener: any TransportListener
    ) {
        let fabric = PosixTransportFabric()
        let listener = try fabric.listen(on: TransportEndpoint("127.0.0.1:0"))
        XCTAssertGreaterThan(listener.port, 0, "端口 0 → 系统分配的实际端口")
        let port = listener.port
        let client = try await fabric.connect(to: TransportEndpoint("127.0.0.1:\(port)"))
        let server = try await Self.withTimeout("accept") { () -> (any Transport)? in
            for await connection in listener.connections { return connection }
            return nil
        }
        return (client, try XCTUnwrap(server), listener)
    }

    /// 监听器泄漏复现：同一端口上已有活动监听器时，再 listen 撞 EADDRINUSE 被拒；
    /// 关掉第一个监听器后，同端口可以立即重新监听。这正是各 Sink 必须在成功/失败/teardown
    /// 三条路径上都关掉反连监听器的原因——不关，重连时在同端口再 listen 就炸。
    func testListenerHoldsPortUntilClosed() async throws {
        let fabric = PosixTransportFabric()
        let first = try fabric.listen(on: TransportEndpoint("127.0.0.1:0"))
        let port = first.port
        XCTAssertGreaterThan(port, 0)

        // 第一个监听器还活着：同端口再 listen 必须失败（真机 Darwin/Linux 即 EADDRINUSE）。
        XCTAssertThrowsError(try fabric.listen(on: TransportEndpoint("127.0.0.1:\(port)"))) { error in
            XCTAssertEqual(error as? TransportError, .addressInUse, "活动监听器未关，重复 listen 应报「地址已被占用」")
        }

        // 关掉第一个 → close() 返回时端口已释放 → 同端口可重新监听（这就是修复要做到的）。
        await first.close()
        let second = try fabric.listen(on: TransportEndpoint("127.0.0.1:\(port)"))
        XCTAssertEqual(second.port, port, "关掉后同端口可重新监听")
        await second.close()
    }

    func testBytesFlowBothWays() async throws {
        let (client, server, listener) = try await loopbackPair()
        try await client.send(Data("ping from client".utf8))
        let atServer = try await Self.read(server, count: 16)
        XCTAssertEqual(atServer, Data("ping from client".utf8))
        try await server.send(Data("pong from server".utf8))
        let atClient = try await Self.read(client, count: 16)
        XCTAssertEqual(atClient, Data("pong from server".utf8))
        await client.close()
        await server.close()
        await listener.close()
    }

    /// 关闭前发出的数据必须全部送达（优雅关闭：先 FIN，不是 RST）。
    func testDataSentBeforeCloseIsFullyDelivered() async throws {
        let (client, server, listener) = try await loopbackPair()
        // 内容只用来比对收发一致，不影响走哪条路；用定种子的随机源，每一遍都是同一份。
        var generator = SeededGenerator(seed: SeededGenerator.seedForThisRun)
        let payload = Data((0..<(3 * 1024 * 1024)).map { _ in UInt8.random(in: 0...255, using: &generator) })
        async let received = Self.readToEnd(client)
        try await server.send(payload)
        await server.close()
        let delivered = try await received
        XCTAssertEqual(delivered.count, payload.count)
        XCTAssertEqual(delivered, payload, "3MB 逐字节一致，随后才是 EOF")
        await client.close()
        await listener.close()
    }

    /// 多个任务并发 `send`：每次 send 的整段数据必须连续出现，不与别的 send 交错
    /// （WebSocket 帧/媒体帧就靠这个保证不被劈开）。
    func testConcurrentSendsAreNotInterleaved() async throws {
        let (client, server, listener) = try await loopbackPair()
        let blockSize = 256 * 1024
        let senders = 8
        async let received = Self.read(server, count: blockSize * senders)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for id in 0..<senders {
                group.addTask { try await client.send(Data(repeating: UInt8(id + 1), count: blockSize)) }
            }
            try await group.waitForAll()
        }
        let stream = try await received
        XCTAssertEqual(stream.count, blockSize * senders)
        var seen = Set<UInt8>()
        for block in 0..<senders {
            let slice = stream[(block * blockSize)..<((block + 1) * blockSize)]
            let first = try XCTUnwrap(slice.first)
            XCTAssertTrue(slice.allSatisfy { $0 == first }, "第 \(block) 块混进了别的 send 的字节")
            seen.insert(first)
        }
        XCTAssertEqual(seen, Set((1...UInt8(senders))), "每个 send 恰好出现一次")
        await client.close()
        await server.close()
        await listener.close()
    }

    func testCloseEndsPeerStreamAndFailsLaterSends() async throws {
        let (client, server, listener) = try await loopbackPair()
        await client.close()
        let rest = try await Self.readToEnd(server)
        XCTAssertTrue(rest.isEmpty, "对端关闭 → 入站流结束")
        do {
            try await client.send(Data([1]))
            XCTFail("关闭后的 send 应失败")
        } catch {
            XCTAssertEqual(error as? TransportError, .closed)
        }
        await server.close()
        await listener.close()
    }

    func testOwnIncomingEndsImmediatelyOnClose() async throws {
        let (client, server, listener) = try await loopbackPair()
        // 对端还开着：自己 close 之后，自己的入站流也要马上结束（上层的 for await 才退得出来）。
        await client.close()
        let rest = try await Self.readToEnd(client)
        XCTAssertTrue(rest.isEmpty)
        await server.close()
        await listener.close()
    }

    #if canImport(Glibc)
    /// 我方已关闭，但对端不理会 FIN、一直往这边灌数据：限时之后必须彻底回收连接（对端的发送随之失败），
    /// 而不是让读线程无限期地陪读下去。对端用裸 socket 写——`PosixTransport` 自己收到 FIN 就会关，测不出这一点。
    func testClosedConnectionIsReclaimedEvenIfPeerKeepsSending() async throws {
        let fabric = PosixTransportFabric()
        let listener = try fabric.listen(on: TransportEndpoint("127.0.0.1:0"))
        let port = listener.port

        let peer = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        XCTAssertGreaterThanOrEqual(peer, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Glibc.connect(peer, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(connected, 0)
        let server = try await Self.withTimeout("accept") { () -> (any Transport)? in
            for await connection in listener.connections { return connection }
            return nil
        }
        await server?.close()

        // 对端线程：不读、不关，只管发；记录发送第一次失败时过了多久。
        let started = Date()
        let failedAfter = try await Self.withTimeout("对端的发送在限时后失败", seconds: 20) { () -> Double in
            await withCheckedContinuation { (done: CheckedContinuation<Double, Never>) in
                Thread.detachNewThread {
                    let chunk = [UInt8](repeating: 0x42, count: 16 * 1024)
                    // 自带 12 秒截止：万一我方一直不回收，这里也会结束，让断言干净地失败而不是挂死。
                    while Glibc.send(peer, chunk, chunk.count, Int32(MSG_NOSIGNAL)) > 0,
                        Date().timeIntervalSince(started) < 12
                    {
                        usleep(2000)
                    }
                    done.resume(returning: Date().timeIntervalSince(started))
                }
            }
        }
        Glibc.close(peer)
        XCTAssertGreaterThan(failedAfter, 1.5, "应先等对端约 2 秒（给它机会正常收尾）")
        XCTAssertLessThan(failedAfter, 6, "但不能无限期等下去")
        await listener.close()
    }
    #endif

    func testConnectToClosedPortIsRefused() async throws {
        let fabric = PosixTransportFabric()
        let listener = try fabric.listen(on: TransportEndpoint("127.0.0.1:0"))
        let port = listener.port
        await listener.close()  // 返回时端口已释放
        do {
            _ = try await fabric.connect(to: TransportEndpoint("127.0.0.1:\(port)"))
            XCTFail("没人监听的端口应连不上")
        } catch {
            XCTAssertEqual(error as? TransportError, .refused)
        }
    }

    func testListenerCloseReleasesPortAndEndsStream() async throws {
        let fabric = PosixTransportFabric()
        let first = try fabric.listen(on: TransportEndpoint("127.0.0.1:0"))
        let port = first.port
        XCTAssertThrowsError(try fabric.listen(on: TransportEndpoint("127.0.0.1:\(port)")), "端口占用中")
        await first.close()
        let ended = try await Self.withTimeout("连接流结束") { () -> Bool in
            for await _ in first.connections {}
            return true
        }
        XCTAssertTrue(ended)
        let second = try fabric.listen(on: TransportEndpoint("127.0.0.1:\(port)"))
        XCTAssertEqual(second.port, port, "关闭后可立即重新绑定同一端口")
        await second.close()
    }

    func testMalformedEndpointsAreRejected() async {
        let fabric = PosixTransportFabric()
        for bad in ["no-port", "127.0.0.1:", ":8080", "127.0.0.1:99999", "127.0.0.1:abc"] {
            XCTAssertThrowsError(try fabric.listen(on: TransportEndpoint(bad)), bad)
        }
    }

    func testLocalAddressesAreDottedQuads() {
        for address in PosixTransportFabric.localIPv4Addresses() {
            let parts = address.split(separator: ".")
            XCTAssertEqual(parts.count, 4, address)
            XCTAssertTrue(parts.allSatisfy { UInt8($0) != nil }, address)
            XCTAssertFalse(address.hasPrefix("127."), "不含回环地址")
        }
    }

    func testSetReadingPausedHoldsDeliveryUntilResumed() async throws {
        let fabric = PosixTransportFabric()
        let listener = try fabric.listen(on: TransportEndpoint("127.0.0.1:0"))
        async let acceptedTask: (any Transport)? = {
            for await conn in listener.connections { return conn }
            return nil
        }()
        let client = try await fabric.connect(to: TransportEndpoint("127.0.0.1:\(listener.port)"))
        let accepted = await acceptedTask
        let server = try XCTUnwrap(accepted)

        final class Collector: @unchecked Sendable {
            private let lock = NSLock()
            private var data = Data()
            func append(_ chunk: Data) { lock.withLock { data.append(chunk) } }
            func snapshot() -> Data { lock.withLock { data } }
        }
        let collector = Collector()
        let reader = Task {
            for await chunk in server.incoming {
                collector.append(chunk)
            }
        }

        server.setReadingPaused(true)
        try? await Task.sleep(nanoseconds: 30_000_000)
        let payload = Data("backpressure-check".utf8)
        try await client.send(payload)
        try? await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertTrue(collector.snapshot().isEmpty, "setReadingPaused(true) 期间不得从内核继续收数据")

        server.setReadingPaused(false)
        let delivered = try await Self.withTimeout("恢复读取后应收到已发数据") {
            while collector.snapshot().count < payload.count {
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
            return collector.snapshot()
        }
        XCTAssertEqual(delivered, payload)

        reader.cancel()
        await client.close()
        await server.close()
        await listener.close()
    }

    // MARK: - SystemRuntime

    func testSystemClockSchedulesAndCancels() async throws {
        let clock = SystemClock()
        let start = clock.now()
        let fired = expectation(description: "到点执行")
        let cancelled = expectation(description: "取消后不执行")
        cancelled.isInverted = true
        _ = clock.schedule(after: .milliseconds(30)) { fired.fulfill() }
        let token = clock.schedule(after: .milliseconds(30)) { cancelled.fulfill() }
        token.cancel()
        await fulfillment(of: [fired], timeout: 10)
        await fulfillment(of: [cancelled], timeout: 0.2)
        XCTAssertGreaterThanOrEqual(clock.now().nanos - start.nanos, 30_000_000, "单调时钟确实走了 ≥30ms")
    }

    func testSystemRandomProducesRequestedLength() {
        let random = SystemRandom()
        XCTAssertEqual(random.bytes(0).count, 0)
        XCTAssertEqual(random.bytes(16).count, 16)
        XCTAssertNotEqual(random.bytes(32), random.bytes(32), "两次 32 字节随机数相同的概率可忽略")
    }
}

/// 「操作」与「计时器」赛跑的一次性信箱：谁先到用谁的（nil = 计时器先到），后到的作废。
private final class TimeoutRace<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var settled = false
    private var outcome: Result<T, any Error>?
    private var waiter: CheckedContinuation<Result<T, any Error>?, Never>?

    func finish(_ value: Result<T, any Error>?) {
        let parked = lock.withLock { () -> CheckedContinuation<Result<T, any Error>?, Never>? in
            guard !settled else { return nil }
            settled = true
            outcome = value
            let parked = waiter
            waiter = nil
            return parked
        }
        parked?.resume(returning: value)
    }

    func wait() async -> Result<T, any Error>? {
        await withCheckedContinuation { (continuation: CheckedContinuation<Result<T, any Error>?, Never>) in
            let ready = lock.withLock { () -> (Bool, Result<T, any Error>?) in
                if settled { return (true, outcome) }
                waiter = continuation
                return (false, nil)
            }
            if ready.0 { continuation.resume(returning: ready.1) }
        }
    }
}
