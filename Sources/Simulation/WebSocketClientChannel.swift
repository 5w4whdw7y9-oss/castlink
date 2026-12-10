import BrowserReceiver
import CastLinkPorts
import Foundation
import WebSocketCodec

/// WebSocket **客户端**通道（扮演浏览器那一侧）：在一条 `Transport` 上做升级握手、收发掩码帧。
///
/// 让 `VirtualCarBrowser` 能走完整的真实协议栈（HTTP 升级 + RFC 6455 帧）去连 `BrowserHTTPListener`，
/// 底下的 `Transport` 可以是内存传输，也可以是真 TCP（回环集成测试）。
public final class WebSocketClientChannel: BrowserChannel, @unchecked Sendable {
    public let incoming: AsyncStream<BrowserMessage>
    private let continuation: AsyncStream<BrowserMessage>.Continuation
    private let transport: any Transport
    private let random: any RandomSource
    private let lock = NSLock()
    private var closeSent = false

    private init(transport: any Transport, random: any RandomSource) {
        self.transport = transport
        self.random = random
        var continuation: AsyncStream<BrowserMessage>.Continuation!
        self.incoming = AsyncStream { continuation = $0 }
        self.continuation = continuation
    }

    /// 发升级请求并等 101。握手被拒（403/426…）或连接断开则抛错。
    /// - Parameter origin: 浏览器会带的 `Origin`；传 nil 表示非浏览器客户端。
    public static func connect(
        over transport: any Transport, host: String, path: String = "/stream", origin: String? = nil,
        random: any RandomSource
    ) async throws -> WebSocketClientChannel {
        let channel = WebSocketClientChannel(transport: transport, random: random)
        let key = random.bytes(16).base64EncodedString()
        // 握手与随后的读循环在同一个任务里跑，共用一个入站迭代器。等 101 这一下没有时限：对面不答也不关就一直等，
        // 所以登记着（用例等不到、或者整个卡在这儿时，`StallWatch` 说得出来）。
        try await StallWatch.shared.waiting("假浏览器等接收页那头答 WebSocket 升级（\(path)）") {
            try await withCheckedThrowingContinuation { (ready: CheckedContinuation<Void, Error>) in
                Task { await channel.run(host: host, path: path, origin: origin, key: key, ready: ready) }
            }
        }
        return channel
    }

    public func send(_ message: BrowserMessage) async throws {
        guard !lock.withLock({ closeSent }) else { throw TransportError.closed }
        let frame: WebSocketFrame
        switch message {
        case .text(let data): frame = WebSocketFrame(opcode: .text, payload: data)
        case .binary(let data): frame = WebSocketFrame(opcode: .binary, payload: data)
        }
        try await transport.send(frame.encoded(maskKey: maskKey()))
    }

    /// 发一个任意帧（测试协议边界用，如 ping、分片、非法帧）。
    public func sendFrame(_ frame: WebSocketFrame) async throws {
        try await transport.send(frame.encoded(maskKey: maskKey()))
    }

    /// 正常关闭（1000）。
    public func close() async { await close(code: 1000) }

    /// 发关闭帧并断开。
    public func close(code: UInt16) async {
        let first = lock.withLock { () -> Bool in
            guard !closeSent else { return false }
            closeSent = true
            return true
        }
        if first { try? await transport.send(WebSocketFrame.close(code: code).encoded(maskKey: maskKey())) }
        await transport.close()
    }

    private func maskKey() -> [UInt8] { [UInt8](random.bytes(4)) }  // 客户端帧必须掩码（RFC 6455 §5.3）

    private func run(
        host: String, path: String, origin: String?, key: String,
        ready: CheckedContinuation<Void, Error>
    ) async {
        var iterator = transport.incoming.makeAsyncIterator()
        var buffer = Data()
        do {
            try await transport.send(
                WebSocketHandshake.upgradeRequest(host: host, path: path, key: key, origin: origin))
            var consumed: Int?
            while true {
                consumed = try WebSocketHandshake.validateResponse(buffer, key: key)
                if consumed != nil { break }
                guard let chunk = await iterator.next() else { throw TransportError.closed }
                buffer.append(chunk)
            }
            buffer = Data(buffer.dropFirst(consumed ?? 0))
        } catch {
            continuation.finish()
            await transport.close()
            ready.resume(throwing: error)
            return
        }
        ready.resume()

        var decoder = WebSocketFrameDecoder(role: .client, maxPayload: 32 << 20)
        var assembler = WebSocketMessageAssembler(maxMessage: 32 << 20)
        decoder.append(buffer)
        do {
            reading: while true {
                while let frame = try decoder.next() {
                    guard let event = try assembler.accept(frame) else { continue }
                    switch event {
                    case .text(let data):
                        continuation.yield(.text(data))
                    case .binary(let data):
                        continuation.yield(.binary(data))
                    case .ping(let payload):
                        try? await sendFrame(WebSocketFrame(opcode: .pong, payload: payload))
                    case .pong:
                        break
                    case .close(let code, _):
                        await close(code: code ?? 1000)
                        break reading
                    }
                }
                guard let chunk = await iterator.next() else { break }
                decoder.append(chunk)
            }
        } catch {
            await close(code: 1002)
        }
        continuation.finish()
        await transport.close()
    }
}

/// 极简 HTTP/1.1 客户端（测试用）：发一个原始请求，读到对端关连接为止（服务端一律 `Connection: close`）。
public enum VirtualHTTPClient {
    public struct Response: Sendable {
        public let status: Int
        /// 头部名小写。
        public let headers: [String: String]
        public let body: Data
    }

    public static func get(_ target: String, host: String, over transport: any Transport) async throws
        -> Response
    {
        try await request("GET \(target) HTTP/1.1\r\nHost: \(host)\r\nAccept: */*\r\n\r\n", over: transport)
    }

    public static func request(_ raw: String, over transport: any Transport) async throws -> Response {
        try await transport.send(Data(raw.utf8))
        var received = Data()
        let asked = raw.prefix { !$0.isNewline }
        await StallWatch.shared.waiting("假浏览器等接收页那头答完「\(asked)」并关连接") {
            for await chunk in transport.incoming { received.append(chunk) }
        }
        guard let split = received.range(of: Data("\r\n\r\n".utf8)) else { throw TransportError.closed }
        let head = String(decoding: received[received.startIndex..<split.lowerBound], as: UTF8.self)
        let lines = head.split(whereSeparator: { $0 == "\r\n" || $0 == "\n" || $0 == "\r" }).map(String.init)
        let statusParts = (lines.first ?? "").split(separator: " ")
        guard statusParts.count >= 2, let status = Int(statusParts[1]) else { throw TransportError.closed }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] =
                line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        return Response(status: status, headers: headers, body: Data(received[split.upperBound...]))
    }
}
