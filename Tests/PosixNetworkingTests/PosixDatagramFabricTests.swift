import CastLinkPorts
import Foundation
import PosixNetworking
import XCTest

/// 真实 UDP 套接字自己的事（契约条款之外）：资源不漏、关闭与发送撞车不出事。全部走回环口。
final class PosixDatagramFabricTests: XCTestCase {
    private let fabric = PosixDatagramFabric()

    private func loopback(_ port: UInt16) -> DatagramEndpoint {
        DatagramEndpoint(host: "127.0.0.1", port: port)
    }

    /// 每个套接字占 3 个描述符（套接字 + 一对叫醒管道）外加一条线程。反复开关，漏一点就会撞上限。
    func testOpeningAndClosingManySocketsLeaksNothing() async throws {
        let before = openDescriptorCount()
        for _ in 0..<400 {
            let socket = try fabric.bind(port: 0, options: DatagramOptions())
            await socket.close()
        }
        XCTAssertEqual(openDescriptorCount(), before, "开关 400 次之后描述符数应回到原样")
    }

    /// 没人显式关就丢掉的套接字，端口与描述符照样收回。
    func testDroppedSocketReleasesItsPort() async throws {
        var port: UInt16 = 0
        do {
            let abandoned = try fabric.bind(port: 0, options: DatagramOptions())
            port = abandoned.localPort
        }
        let deadline = Date().addingTimeInterval(5)
        while true {
            do {
                let successor = try fabric.bind(port: port, options: DatagramOptions())
                await successor.close()
                return
            } catch DatagramError.addressInUse {
                guard Date() < deadline else { return XCTFail("丢弃 5 秒后端口 \(port) 仍被占着") }
                try await Task.sleep(nanoseconds: 2_000_000)
            }
        }
    }

    /// 一边狂发一边关：每次发送要么成功、要么报 closed，不崩、不报别的错。
    func testSendRacingCloseEitherSucceedsOrReportsClosed() async throws {
        for _ in 0..<50 {
            let receiver = try fabric.bind(port: 0, options: DatagramOptions())
            let sender = try fabric.bind(port: 0, options: DatagramOptions())
            let destination = loopback(receiver.localPort)
            let senders = (0..<4).map { _ in
                Task { () -> [DatagramError] in
                    var unexpected: [DatagramError] = []
                    for _ in 0..<200 {
                        do {
                            try await sender.send(Data([1, 2, 3]), to: destination)
                        } catch DatagramError.closed {
                            break
                        } catch let error as DatagramError {
                            unexpected.append(error)
                        } catch {
                            unexpected.append(.sendFailed("\(error)"))
                        }
                    }
                    return unexpected
                }
            }
            await Task.yield()
            await sender.close()
            for task in senders {
                let unexpected = await task.value
                XCTAssertEqual(unexpected, [], "关闭与发送撞车时只应报 closed")
            }
            await receiver.close()
        }
    }

    /// 关闭的同时别人正挂在接收流上：流正常结束，不会永远挂着。
    func testCloseEndsAPendingReceive() async throws {
        let socket = try fabric.bind(port: 0, options: DatagramOptions())
        let inbox = Inbox(socket.incoming)
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertFalse(inbox.isFinished)
        await socket.close()
        try await inbox.waitUntilFinished()
        XCTAssertEqual(inbox.packets, [])
    }

    /// 300 个小报一个不少、顺序不乱，9000 字节的大报原样到达。
    ///
    /// 发送方按接收进度走（每 8 个等对方收齐再发下一批）：UDP 在接收缓冲满了时会丢报，
    /// 一口气灌进去而接收线程恰好没轮到时，丢报是协议允许的，不是这里要验的东西。
    func testPacedStreamAndLargeDatagramArriveIntact() async throws {
        let receiver = try fabric.bind(port: 0, options: DatagramOptions())
        let sender = try fabric.bind(port: 0, options: DatagramOptions())
        let destination = loopback(receiver.localPort)
        let inbox = Inbox(receiver.incoming)
        let small = (0..<300).map { index in withUnsafeBytes(of: UInt32(index).bigEndian) { Data($0) } }
        for (index, payload) in small.enumerated() {
            try await sender.send(payload, to: destination)
            if index % 8 == 7 { try await inbox.wait(count: index + 1) }
        }
        let large = Data((0..<9000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        try await sender.send(large, to: destination)

        let received = try await inbox.wait(count: 301)
        XCTAssertEqual(received.map(\.data), small + [large])
        XCTAssertEqual(Set(received.map(\.from)), [loopback(sender.localPort)])
        await sender.close()
        await receiver.close()
    }

    /// 发给没人收的端口会引来「端口不可达」；套接字不因此停止收报。
    func testSocketKeepsReceivingAfterPortUnreachable() async throws {
        let placeholder = try fabric.bind(port: 0, options: DatagramOptions())
        let unused = placeholder.localPort
        await placeholder.close()

        let socket = try fabric.bind(port: 0, options: DatagramOptions())
        let peer = try fabric.bind(port: 0, options: DatagramOptions())
        let inbox = Inbox(socket.incoming)
        for _ in 0..<20 { try await socket.send(Data([0]), to: loopback(unused)) }
        try await peer.send(Data([42]), to: loopback(socket.localPort))
        let received = try await inbox.wait(count: 1)
        XCTAssertEqual(received[0].data, Data([42]))
        XCTAssertFalse(inbox.isFinished, "接收没有因为前面的「端口不可达」而停掉")
        await socket.close()
        await peer.close()
    }

    /// 指定接收缓冲（如 CarPlay 音频 UDP 512 KiB）可正常绑定并收发回环数据报。
    func testReceiveBufferBytesOptionBindsAndDeliversLoopbackDatagram() async throws {
        let receiver = try fabric.bind(port: 0, options: DatagramOptions(receiveBufferBytes: 512 * 1024))
        let sender = try fabric.bind(port: 0, options: DatagramOptions())
        let inbox = Inbox(receiver.incoming)
        let payload = Data([0x80, 0x60, 0x00, 0x01])
        try await sender.send(payload, to: loopback(receiver.localPort))
        let received = try await inbox.wait(count: 1)
        XCTAssertEqual(received[0].data, payload)
        await sender.close()
        await receiver.close()
    }

    private func openDescriptorCount() -> Int {
        (0..<4096).reduce(0) { count, descriptor in
            fcntl(Int32(descriptor), F_GETFD) != -1 ? count + 1 : count
        }
    }
}

/// 在后台收一个套接字的数据报并记下来；等待一律带时限，超时是失败，不会把整个测试进程挂住。
private final class Inbox: @unchecked Sendable {
    private let lock = NSLock()
    private var received: [DatagramPacket] = []
    private var finished = false
    private var task: Task<Void, Never>?

    init(_ stream: AsyncStream<DatagramPacket>) {
        task = Task { [weak self] in
            for await packet in stream {
                guard let self else { return }
                self.lock.withLock { self.received.append(packet) }
            }
            self?.lock.withLock { self?.finished = true }
        }
    }

    deinit { task?.cancel() }

    var packets: [DatagramPacket] { lock.withLock { received } }
    var isFinished: Bool { lock.withLock { finished } }

    @discardableResult
    func wait(count: Int, seconds: Double = 10, file: StaticString = #filePath, line: UInt = #line)
        async throws
        -> [DatagramPacket]
    {
        let deadline = Date().addingTimeInterval(seconds)
        while packets.count < count {
            guard Date() < deadline else {
                XCTFail("等了 \(seconds) 秒只收到 \(packets.count) 个数据报，应有 \(count) 个", file: file, line: line)
                throw DatagramError.sendFailed("等待超时")
            }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        return packets
    }

    func waitUntilFinished(seconds: Double = 10, file: StaticString = #filePath, line: UInt = #line)
        async throws
    {
        let deadline = Date().addingTimeInterval(seconds)
        while !isFinished {
            guard Date() < deadline else {
                XCTFail("等了 \(seconds) 秒接收流仍未结束", file: file, line: line)
                throw DatagramError.sendFailed("等待超时")
            }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
    }
}
