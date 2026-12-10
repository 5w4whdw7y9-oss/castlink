#if canImport(Network)
import AppleNetworking
import CastLinkPorts
import Foundation
import PortContracts
import XCTest

/// Network.framework 适配器对「任务被取消」的处理里，契约管不到的两个分支。
///
/// 契约验的是：取消之后挂起的 connect / send 很快返回、连接随之作废。这里验的是：
/// - 从已经被取消的任务里发的消息，写得动就照常发出去（收尾时发的最后一条消息不因此丢掉）；
/// - 已经被取消的任务去 connect，抛的是 `CancellationError`。
final class NWCancellationTests: XCTestCase {
    private let fabric = NWTransportFabric(connectTimeoutSeconds: 30, sendStallSeconds: 30)

    private struct ListenerGaveNoConnection: Error, CustomStringConvertible {
        let description = "监听器没有给出连接"
    }

    private static func accept(_ listener: any TransportListener) async throws -> any Transport {
        for await connection in listener.connections { return connection }
        throw ListenerGaveNoConnection()
    }

    func testSendFromAnAlreadyCancelledTaskStillGoesOut() async throws {
        let (listener, _, client) = try await TransportContract.listenAndConnect(on: fabric)
        let server = try await Self.accept(listener)
        var expected = ""
        for round in 0..<20 {
            let text = "bye-\(round);"
            expected += text
            let message = Data(text.utf8)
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
        // 宽限（0.1 秒）过了之后连接没有被收掉：再发一条，照常到。
        try await Task.sleep(nanoseconds: 300_000_000)
        try await server.send(Data("end".utf8))
        expected += "end"
        let wanted = expected
        let reading = Task { () -> String in
            var received = Data()
            for await chunk in client.incoming {
                received.append(chunk)
                if received.count >= wanted.utf8.count { break }
            }
            return String(decoding: received, as: UTF8.self)
        }
        let deadline = Date().addingTimeInterval(5)
        var received: String?
        let box = ResultBox()
        Task { box.set(await reading.value) }
        while received == nil, Date() < deadline {
            received = box.value
            if received == nil { try await Task.sleep(nanoseconds: 5_000_000) }
        }
        reading.cancel()
        XCTAssertEqual(received, expected)
        await client.close()
        await server.close()
        await listener.close()
    }

    private final class ResultBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: String?
        var value: String? { lock.withLock { stored } }
        func set(_ value: String) { lock.withLock { stored = value } }
    }

    func testConnectFromAnAlreadyCancelledTaskThrowsCancellation() async throws {
        let listener = try fabric.listen(on: TransportEndpoint("127.0.0.1:0"))
        let port = listener.port
        let accepting = Task {
            for await connection in listener.connections { await connection.close() }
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
        await listener.close()
        accepting.cancel()
    }
}
#endif
