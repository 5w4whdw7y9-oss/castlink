import Foundation
import XCTest

@testable import CableHost

#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#else
import Darwin
#endif

final class PortForwarderTests: XCTestCase {
    private var service: FakeMuxService!
    private var forwarder: PortForwarder!
    private let log = EventLog()

    override func tearDown() {
        forwarder?.stop()
        service?.stop()
        forwarder = nil
        service = nil
    }

    /// 起假服务和转发器，返回转发出来的本机端口。
    private func forward(_ behaviour: FakeMuxService.Port?, devicePort: UInt16 = 10922) throws -> UInt16 {
        service = try FakeMuxService(ports: behaviour.map { [devicePort: $0] } ?? [:])
        let log = log
        forwarder = PortForwarder(
            client: UsbmuxClient(socketPath: service.path, replyTimeout: 2),
            deviceID: FakeMuxService.phone.id,
            devicePort: devicePort
        ) { log.record($0) }
        return try forwarder.start(localPort: 0)
    }

    func testBytesGoBothWaysThroughTheLocalPort() throws {
        let port = try forward(.echo)
        let local = try HostSocket.connectTCP(host: "127.0.0.1", port: port)
        let payload = Wire.pattern(300_000, seed: 1)
        Thread.detachNewThread { try? HostSocket.writeAll(local, payload) }
        XCTAssertEqual(Wire.read(local, count: payload.count), payload)
        XCTAssertEqual(log.wait(for: 1), [.opened(connection: 1)])
        XCTAssertEqual(service.requests, [.init(type: "Connect", deviceID: 7, portField: 43562)])

        HostSocket.closeDescriptor(local)
        XCTAssertEqual(
            log.wait(for: 2).last,
            .closed(connection: 1, toDevice: payload.count, fromDevice: payload.count, endedBy: .local))
    }

    func testEachLocalConnectionGetsItsOwnTunnel() throws {
        let port = try forward(.echo)
        let done = DispatchGroup()
        let failures = EventLogOfStrings()
        for index in 0..<6 {
            done.enter()
            Thread.detachNewThread {
                defer { done.leave() }
                guard let local = try? HostSocket.connectTCP(host: "127.0.0.1", port: port) else {
                    return failures.add("第 \(index) 条连不上")
                }
                defer { HostSocket.closeDescriptor(local) }
                let payload = Wire.pattern(40_000 + index * 1000, seed: UInt8(index))
                Thread.detachNewThread { try? HostSocket.writeAll(local, payload) }
                HostSocket.setReceiveTimeout(local, seconds: Wire.patience)
                var got = Data()
                while got.count < payload.count, let chunk = try? HostSocket.read(local), !chunk.isEmpty {
                    got.append(chunk)
                }
                if got != payload { failures.add("第 \(index) 条收到 \(got.count) 字节，内容和发的不一样") }
            }
        }
        XCTAssertEqual(done.wait(timeout: .now() + 20), .success)
        XCTAssertEqual(failures.all, [])
        let events = log.wait(for: 12)
        XCTAssertEqual(Set(service.requests.map(\.portField)), [43562])
        XCTAssertEqual(service.requests.count, 6)
        XCTAssertEqual(events.filter { if case .opened = $0 { return true } else { return false } }.count, 6)
        for index in 0..<6 {
            let expected = 40_000 + index * 1000
            XCTAssertTrue(
                events.contains { event in
                    if case .closed(_, expected, expected, .local) = event {
                        return true
                    } else {
                        return false
                    }
                }, "\(expected) 字节的那一条没有照数记下来：\(events)")
        }
    }

    func testAPortNobodyListensOnClosesTheLocalConnectionAndSaysWhy() throws {
        let port = try forward(nil)
        let local = try HostSocket.connectTCP(host: "127.0.0.1", port: port)
        defer { HostSocket.closeDescriptor(local) }
        XCTAssertEqual(Wire.readToEnd(local), Data())
        guard case .notOpened(connection: 1, let reason)? = log.wait(for: 1).first else {
            return XCTFail("应该报「没通」：\(log.all)")
        }
        XCTAssertTrue(reason.contains("监听"), reason)
    }

    func testServiceGoneClosesTheLocalConnectionAndSaysWhy() throws {
        let port = try forward(.echo)
        service.stop()
        let local = try HostSocket.connectTCP(host: "127.0.0.1", port: port)
        defer { HostSocket.closeDescriptor(local) }
        XCTAssertEqual(Wire.readToEnd(local), Data())
        guard case .notOpened(connection: 1, let reason)? = log.wait(for: 1).first else {
            return XCTFail("应该报「没通」：\(log.all)")
        }
        XCTAssertTrue(reason.contains("复用服务"), reason)
        XCTAssertFalse(reason.contains("监听"), "服务不在，不能说成设备上没人监听：\(reason)")
    }

    func testTheDeviceHangingUpEndsTheLocalConnection() throws {
        let port = try forward(.hangsUp)
        let local = try HostSocket.connectTCP(host: "127.0.0.1", port: port)
        defer { HostSocket.closeDescriptor(local) }
        XCTAssertEqual(Wire.readToEnd(local), Data())
        XCTAssertEqual(
            log.wait(for: 2),
            [.opened(connection: 1), .closed(connection: 1, toDevice: 0, fromDevice: 0, endedBy: .device)])
    }

    func testBytesTheDeviceSendsFirstReachTheLocalSide() throws {
        let greeting = Wire.pattern(5000, seed: 4)
        let port = try forward(.greetsInTheSameWrite(greeting))
        let local = try HostSocket.connectTCP(host: "127.0.0.1", port: port)
        defer { HostSocket.closeDescriptor(local) }
        XCTAssertEqual(Wire.read(local, count: greeting.count), greeting)
    }

    func testTheLocalSideFinishingItsSendingStillGetsTheReply() throws {
        let port = try forward(.countsThenReplies)
        let local = try HostSocket.connectTCP(host: "127.0.0.1", port: port)
        defer { HostSocket.closeDescriptor(local) }
        try HostSocket.writeAll(local, Wire.pattern(70_000, seed: 2))
        HostSocket.closeWriting(local)
        XCTAssertEqual(String(decoding: Wire.readToEnd(local), as: UTF8.self), "收到 70000 字节")
        XCTAssertEqual(
            log.wait(for: 2).last,
            .closed(
                connection: 1, toDevice: 70_000, fromDevice: Data("收到 70000 字节".utf8).count, endedBy: .local))
    }

    func testStoppingDisconnectsWhatIsInFlightAndClosesThePort() throws {
        let port = try forward(.echo)
        let local = try HostSocket.connectTCP(host: "127.0.0.1", port: port)
        defer { HostSocket.closeDescriptor(local) }
        try HostSocket.writeAll(local, Data([1, 2, 3]))
        XCTAssertEqual(Wire.read(local, count: 3), Data([1, 2, 3]))

        forwarder.stop()
        XCTAssertEqual(Wire.readToEnd(local), Data(), "在途的连接要被断开")
        XCTAssertEqual(
            log.all,
            [.opened(connection: 1), .closed(connection: 1, toDevice: 3, fromDevice: 3, endedBy: .stopped)],
            "stop 返回时在途的连接已经收尾")
        XCTAssertThrowsError(try HostSocket.connectTCP(host: "127.0.0.1", port: port), "端口已经不再监听")
        forwarder.stop()
    }

    func testStoppingWithNothingInFlight() throws {
        _ = try forward(.echo)
        forwarder.stop()
        forwarder.stop()
        XCTAssertEqual(log.all, [])
    }

    func testAPortAlreadyTakenIsReportedAtStart() throws {
        let port = try forward(.echo)
        let second = PortForwarder(
            client: UsbmuxClient(socketPath: service.path), deviceID: 7, devicePort: 10922)
        XCTAssertThrowsError(try second.start(localPort: port))
        second.stop()
    }

    /// 回归：stop() 绝不对已经自然关闭并被同进程复用的描述符调 shutdown。
    func testStoppingDoesNotInterruptReusedDescriptorsOfAConnectionThatClosedMeanwhile() throws {
        let port = try forward(.echo)
        let first = try HostSocket.connectTCP(host: "127.0.0.1", port: port)
        try HostSocket.writeAll(first, Data([7]))
        XCTAssertEqual(Wire.read(first, count: 1), Data([7]))
        XCTAssertEqual(log.wait(for: 1), [.opened(connection: 1)])

        // 另外起一个无关的本机监听口，用来在连接 #1 关完之后立刻抢占它刚放出来的描述符编号。
        let unrelatedListener = try HostSocket.listenTCP(host: "127.0.0.1", port: 0)
        defer { HostSocket.closeDescriptor(unrelatedListener.descriptor) }

        let claimedPairs = ClaimedPairs()
        let log = self.log
        forwarder.beforeInterruptForTesting = {
            // 连接 #1 自己先结束，serve() 随即从 active 移除并 close(local) / close(tunnel)。
            HostSocket.closeDescriptor(first)
            _ = log.wait(for: 2)
            // POSIX 分配最小空闲描述符：连建几对无关 TCP 套接字，必然复用刚释放的描述符编号。
            for _ in 0..<4 {
                if let client = try? HostSocket.connectTCP(host: "127.0.0.1", port: unrelatedListener.port),
                    let server = HostSocket.acceptOne(unrelatedListener.descriptor)
                {
                    claimedPairs.add((client, server))
                }
            }
        }

        forwarder.stop()
        let pairs = claimedPairs.all
        defer {
            for (client, server) in pairs {
                HostSocket.closeDescriptor(client)
                HostSocket.closeDescriptor(server)
            }
        }
        XCTAssertEqual(pairs.count, 4)
        for (index, pair) in pairs.enumerated() {
            let probe = Data("ok-\(index)".utf8)
            try HostSocket.writeAll(pair.0, probe)
            XCTAssertEqual(Wire.read(pair.1, count: probe.count), probe, "第 \(index) 对无关连接不能被 stop() 误断")
            try HostSocket.writeAll(pair.1, probe)
            XCTAssertEqual(Wire.read(pair.0, count: probe.count), probe, "第 \(index) 对无关连接双向都要保持通畅")
        }
    }

    /// 回归：poll 报可读后、accept 前连接消失（如对端 RST 撤连）时，监听口非阻塞绝不卡死 stop()。
    func testStoppingDoesNotDeadlockIfPendingConnectionVanishesBetweenPollAndAccept() throws {
        let port = try forward(.echo)
        let drained = DispatchSemaphore(value: 0)
        let enteredOnce = OnceFlag()
        forwarder.beforeAcceptForTesting = { listener in
            guard enteredOnce.take() else { return }
            // 抽干刚触发 poll 的那条待接连接，模拟对端在 poll → accept 空当里把连接撤掉。
            if case .accepted(let stolen) = HostSocket.acceptNonBlocking(listener) {
                HostSocket.closeDescriptor(stolen)
            }
            drained.signal()
        }

        let transient = try HostSocket.connectTCP(host: "127.0.0.1", port: port)
        defer { HostSocket.closeDescriptor(transient) }
        XCTAssertEqual(drained.wait(timeout: .now() + Wire.patience), .success)

        let stopped = DispatchSemaphore(value: 0)
        let forwarder = self.forwarder!
        Thread.detachNewThread {
            forwarder.stop()
            stopped.signal()
        }
        XCTAssertEqual(
            stopped.wait(timeout: .now() + 2), .success,
            "监听口必须是非阻塞的，不能因为待接连接消失而卡死在 accept 里导致 stop() 死锁")
    }

    /// 回归：非阻塞监听口无连接时不阻塞；接出的新连接切回阻塞；异常码归类不静默退监听。
    func testNonBlockingAcceptAndErrorClassification() throws {
        let bound = try HostSocket.listenTCP(host: "127.0.0.1", port: 0)
        defer { HostSocket.closeDescriptor(bound.descriptor) }
        try HostSocket.setNonBlocking(bound.descriptor, true)

        XCTAssertEqual(HostSocket.acceptNonBlocking(bound.descriptor), .retry)

        let client = try HostSocket.connectTCP(host: "127.0.0.1", port: bound.port)
        defer { HostSocket.closeDescriptor(client) }
        var accepted: Int32 = -1
        let deadline = Date().addingTimeInterval(Wire.patience)
        while Date() < deadline {
            if case .accepted(let fd) = HostSocket.acceptNonBlocking(bound.descriptor) {
                accepted = fd
                break
            }
            Thread.sleep(forTimeInterval: 0.005)
        }
        XCTAssertGreaterThanOrEqual(accepted, 0)
        defer { if accepted >= 0 { HostSocket.closeDescriptor(accepted) } }
        let flags = fcntl(accepted, F_GETFL, 0)
        XCTAssertEqual(flags & O_NONBLOCK, 0, "接出的连接在 macOS / Linux 上都必须恢复为阻塞")

        XCTAssertEqual(HostSocket.classifyAcceptError(EAGAIN), .retry)
        XCTAssertEqual(HostSocket.classifyAcceptError(EWOULDBLOCK), .retry)
        XCTAssertEqual(HostSocket.classifyAcceptError(ECONNABORTED), .retry)
        XCTAssertEqual(HostSocket.classifyAcceptError(EMFILE), .busy)
        XCTAssertEqual(HostSocket.classifyAcceptError(ENFILE), .busy)
        XCTAssertEqual(HostSocket.classifyAcceptError(EBADF), .closed)
    }

    /// 回归：writeAll 遇到 send 返回 0 立即报 EPIPE，不再死循环；部分写和 EINTR 照常写完。
    func testWriteAllRejectsZeroByteProgressAndHandlesPartialWritesAndEINTR() throws {
        var zeroCalls = 0
        XCTAssertThrowsError(
            try HostSocket.writeAll(Data([1, 2, 3])) { _, _ in
                zeroCalls += 1
                if zeroCalls >= 5 {
                    errno = EIO
                    return -1
                }
                return 0
            }
        ) { error in
            XCTAssertEqual(error as? HostSocket.Failure, HostSocket.Failure(call: "send", code: EPIPE))
        }
        XCTAssertEqual(zeroCalls, 1)

        var received = Data()
        var step = 0
        try HostSocket.writeAll(Data([10, 20, 30, 40, 50])) { pointer, count in
            step += 1
            if step == 2 {
                errno = EINTR
                return -1
            }
            let take = min(2, count)
            received.append(Data(bytes: pointer, count: take))
            return take
        }
        XCTAssertEqual(received, Data([10, 20, 30, 40, 50]))

        XCTAssertThrowsError(
            try HostSocket.writeAll(Data([1])) { _, _ in
                errno = ECONNRESET
                return -1
            }
        ) { error in
            XCTAssertEqual(error as? HostSocket.Failure, HostSocket.Failure(call: "send", code: ECONNRESET))
        }
    }
}

final class ClaimedPairs: @unchecked Sendable {
    private let lock = NSLock()
    private var pairs: [(Int32, Int32)] = []

    func add(_ pair: (Int32, Int32)) { lock.withLock { pairs.append(pair) } }
    var all: [(Int32, Int32)] { lock.withLock { pairs } }
}

final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var taken = false

    func take() -> Bool {
        lock.withLock {
            guard !taken else { return false }
            taken = true
            return true
        }
    }
}

final class EventLogOfStrings: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    func add(_ line: String) { lock.withLock { lines.append(line) } }
    var all: [String] { lock.withLock { lines } }
}
