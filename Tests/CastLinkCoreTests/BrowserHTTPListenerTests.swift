import BrowserReceiver
import CastLinkCore
import CastLinkPorts
import Foundation
import WebSocketCodec
import XCTest

@testable import Simulation

/// 浏览器接收端的真实监听口（HTTP 发页 + WebSocket 升级），架在内存传输上测全协议栈：
/// 这里的「浏览器」发的是真实的 HTTP 请求字节与 RFC 6455 掩码帧。
/// 同一份监听代码架在真 TCP 上的回环测试见 `PosixNetworkingTests`，真 Chrome 见 `Tools/browser-e2e`。
final class BrowserHTTPListenerTests: XCTestCase {
    private static let endpoint = TransportEndpoint("192.168.1.23:8080")
    private static let host = "192.168.1.23:8080"
    private var endpoint: TransportEndpoint { Self.endpoint }
    private var host: String { Self.host }

    private actor ViewerCollector {
        private(set) var channels: [any BrowserChannel] = []
        private(set) var finished = false
        func add(_ channel: any BrowserChannel) { channels.append(channel) }
        func finish() { finished = true }
        func count() -> Int { channels.count }
        func first() -> (any BrowserChannel)? { channels.first }
    }

    /// 收集某个观众通道上到达的消息。
    private actor MessageCollector {
        private(set) var messages: [BrowserMessage] = []
        private(set) var finished = false
        func add(_ message: BrowserMessage) { messages.append(message) }
        func finish() { finished = true }
        func count() -> Int { messages.count }
    }

    private struct Server: Sendable {
        let fabric: InMemoryFabric
        let clock: VirtualClock
        let listener: BrowserHTTPListener
        let viewers: ViewerCollector
    }

    private func makeServer(
        _ configuration: BrowserHTTPListener.Configuration = BrowserHTTPListener.Configuration()
    ) throws -> Server {
        let clock = VirtualClock()
        let fabric = InMemoryFabric(clock: clock)
        let listener = BrowserHTTPListener(
            listener: try fabric.listen(on: endpoint), clock: clock, configuration: configuration)
        let viewers = ViewerCollector()
        Task {
            for await channel in listener.viewers { await viewers.add(channel) }
            await viewers.finish()
        }
        addTeardownBlock { await listener.close() }
        return Server(fabric: fabric, clock: clock, listener: listener, viewers: viewers)
    }

    // 下面这些读到「对端关连接」为止的操作都限时：服务端万一不关，测试失败而不是挂死。

    private func request(_ server: Server, _ raw: String) async throws -> VirtualHTTPClient.Response {
        try await withTimeout("HTTP 响应") {
            try await VirtualHTTPClient.request(raw, over: try await server.fabric.connect(to: Self.endpoint))
        }
    }

    private func get(_ server: Server, _ target: String, host: String? = nil) async throws
        -> VirtualHTTPClient.Response
    {
        try await withTimeout("HTTP 响应 \(target)") {
            try await VirtualHTTPClient.get(
                target, host: host ?? Self.host, over: try await server.fabric.connect(to: Self.endpoint))
        }
    }

    /// 像浏览器那样连 WebSocket（带同源 Origin）。
    private static func openWebSocket(_ server: Server, origin: String? = nil, host: String? = nil)
        async throws
        -> WebSocketClientChannel
    {
        let hostValue = host ?? Self.host
        return try await withTimeout("WebSocket 握手") {
            try await WebSocketClientChannel.connect(
                over: try await server.fabric.connect(to: Self.endpoint), host: hostValue,
                origin: origin ?? "http://\(hostValue)", random: DeterministicRandom())
        }
    }

    private func openWebSocket(_ server: Server, origin: String? = nil, host: String? = nil) async throws
        -> WebSocketClientChannel
    {
        try await Self.openWebSocket(server, origin: origin, host: host)
    }

    /// 服务端为第一个连上来的浏览器产出的通道（「手机侧」）。
    private func firstViewer(_ server: Server) async throws -> any BrowserChannel {
        let channel = await server.viewers.first()
        return try XCTUnwrap(channel)
    }

    private func collect(_ channel: any BrowserChannel) -> MessageCollector {
        let collector = MessageCollector()
        Task {
            for await message in channel.incoming { await collector.add(message) }
            await collector.finish()
        }
        return collector
    }

    /// 手工完成握手，之后直接收发原始字节（测协议违例用）。返回连接与握手响应之后多读到的字节。
    private func rawWebSocket(_ server: Server, appending extra: Data = Data()) async throws -> (
        any Transport, Data
    ) {
        try await withTimeout("WebSocket 握手（原始）") {
            let transport = try await server.fabric.connect(to: Self.endpoint)
            let key = "AQIDBAUGBwgJCgsMDQ4PEA=="
            try await transport.send(
                WebSocketHandshake.upgradeRequest(
                    host: Self.host, path: "/stream", key: key, origin: "http://\(Self.host)") + extra)
            var buffer = Data()
            for await chunk in transport.incoming {
                buffer.append(chunk)
                if let consumed = try WebSocketHandshake.validateResponse(buffer, key: key) {
                    return (transport, Data(buffer.dropFirst(consumed)))
                }
            }
            throw TransportError.closed
        }
    }

    /// 读服务端发来的帧，直到连接关闭。
    private func serverFrames(_ transport: any Transport, initial: Data = Data()) async throws
        -> [WebSocketFrame]
    {
        try await withTimeout("服务端关闭连接") {
            var decoder = WebSocketFrameDecoder(role: .client)
            decoder.append(initial)
            var frames: [WebSocketFrame] = []
            while let frame = try decoder.next() { frames.append(frame) }
            for await chunk in transport.incoming {
                decoder.append(chunk)
                while let frame = try decoder.next() { frames.append(frame) }
            }
            return frames
        }
    }

    private func closeCode(_ frame: WebSocketFrame?) -> UInt16? {
        guard let frame, frame.opcode == .close, frame.payload.count >= 2 else { return nil }
        return (UInt16(frame.payload[frame.payload.startIndex]) << 8)
            | UInt16(frame.payload[frame.payload.startIndex + 1])
    }

    // MARK: - 发接收页

    func testServesReceiverPage() async throws {
        let server = try makeServer()
        let response = try await get(server, "/")
        XCTAssertEqual(response.status, 200)
        XCTAssertEqual(response.headers["content-type"], "text/html; charset=utf-8")
        XCTAssertEqual(response.headers["cache-control"], "no-store", "页面随版本变，不让车机浏览器缓存旧版")
        XCTAssertEqual(response.headers["x-content-type-options"], "nosniff")
        XCTAssertEqual(response.headers["x-frame-options"], "DENY", "不让别的页面把接收页嵌进框里引人去点")
        XCTAssertEqual(response.headers["content-security-policy"], "frame-ancestors 'none'")
        XCTAssertEqual(response.headers["referrer-policy"], "no-referrer", "接收页的地址不带给别处")
        XCTAssertEqual(response.headers["connection"], "close")
        XCTAssertEqual(response.body, Data(BrowserReceiverPage.html.utf8))
        XCTAssertEqual(response.headers["content-length"], String(response.body.count))
    }

    func testPageAliasesAndQueryString() async throws {
        let server = try makeServer()
        for target in ["/index.html", "/?decoder=mse", "/index.html?x=1"] {
            let response = try await get(server, target)
            XCTAssertEqual(response.status, 200, target)
            XCTAssertFalse(response.body.isEmpty, target)
        }
    }

    func testHeadSendsHeadersOnly() async throws {
        let server = try makeServer()
        let response = try await request(server, "HEAD / HTTP/1.1\r\nHost: \(host)\r\n\r\n")
        XCTAssertEqual(response.status, 200)
        XCTAssertTrue(response.body.isEmpty)
        XCTAssertEqual(response.headers["content-length"], String(BrowserReceiverPage.html.utf8.count))
    }

    func testUnknownPathAndMethod() async throws {
        let server = try makeServer()
        let missing = try await get(server, "/favicon.ico")
        XCTAssertEqual(missing.status, 404)
        let post = try await request(server, "POST / HTTP/1.1\r\nHost: \(host)\r\nContent-Length: 0\r\n\r\n")
        XCTAssertEqual(post.status, 405)
        XCTAssertEqual(post.headers["allow"], "GET, HEAD")
    }

    func testMalformedAndOversizedRequests() async throws {
        let server = try makeServer(BrowserHTTPListener.Configuration(maxRequestHead: 512))
        let malformed = try await request(server, "NOT-HTTP\r\n\r\n")
        XCTAssertEqual(malformed.status, 400)
        let oversized = try await request(
            server, "GET / HTTP/1.1\r\nHost: \(host)\r\nX-Pad: " + String(repeating: "a", count: 2000))
        XCTAssertEqual(oversized.status, 431)
    }

    // MARK: - WebSocket

    func testUpgradeYieldsBidirectionalViewerChannel() async throws {
        let server = try makeServer()
        let browser = try await openWebSocket(server)
        try await waitUntil("握手成功后产出观众通道") { await server.viewers.count() == 1 }
        let phoneSide = try await firstViewer(server)
        let toPhone = collect(phoneSide)
        let toBrowser = collect(browser)

        try await browser.send(.text(Data(#"{"type":"ready"}"#.utf8)))
        try await waitUntil("浏览器→手机 文本") { await toPhone.count() == 1 }
        let received = await toPhone.messages
        XCTAssertEqual(received, [.text(Data(#"{"type":"ready"}"#.utf8))])

        // 手机→浏览器：小帧、要用 16 位长度的帧、要用 64 位长度的大帧（一个 1080p 关键帧的量级）。
        let payloads = [
            Data([1, 2, 3]), Data(repeating: 7, count: 300), Data((0..<200_000).map { UInt8($0 & 0xFF) }),
        ]
        for payload in payloads { try await phoneSide.send(.binary(payload)) }
        try await phoneSide.send(.text(Data("你好".utf8)))
        try await waitUntil("手机→浏览器 全部到达") { await toBrowser.count() == 4 }
        let delivered = await toBrowser.messages
        let expected: [BrowserMessage] = payloads.map { .binary($0) } + [.text(Data("你好".utf8))]
        XCTAssertEqual(delivered, expected, "内容与顺序都不变")
        await browser.close()
    }

    func testFramesSentTogetherWithHandshakeAreNotLost() async throws {
        let server = try makeServer()
        // 浏览器可能把握手请求和第一帧放在同一个 TCP 段里发出。
        let firstFrame = WebSocketFrame(opcode: .text, payload: Data("early".utf8)).encoded(maskKey: [
            1, 2, 3, 4,
        ])
        let (transport, _) = try await rawWebSocket(server, appending: firstFrame)
        try await waitUntil("观众通道") { await server.viewers.count() == 1 }
        let toPhone = collect(try await firstViewer(server))
        try await waitUntil("随握手到达的帧也被处理") { await toPhone.count() == 1 }
        let messages = await toPhone.messages
        XCTAssertEqual(messages, [.text(Data("early".utf8))])
        await transport.close()
    }

    func testFragmentedMessageAndPing() async throws {
        let server = try makeServer()
        let (transport, leftover) = try await rawWebSocket(server)
        try await waitUntil("观众通道") { await server.viewers.count() == 1 }
        let toPhone = collect(try await firstViewer(server))

        let mask: [UInt8] = [9, 8, 7, 6]
        try await transport.send(
            WebSocketFrame(fin: false, opcode: .text, payload: Data("to".utf8)).encoded(maskKey: mask))
        try await transport.send(
            WebSocketFrame(opcode: .ping, payload: Data("hb".utf8)).encoded(maskKey: mask))
        try await transport.send(
            WebSocketFrame(opcode: .continuation, payload: Data("uch".utf8)).encoded(maskKey: mask))
        try await waitUntil("分片消息拼好") { await toPhone.count() == 1 }
        let messages = await toPhone.messages
        XCTAssertEqual(messages, [.text(Data("touch".utf8))])

        try await transport.send(WebSocketFrame.close(code: 1000).encoded(maskKey: mask))
        let frames = try await serverFrames(transport, initial: leftover)
        XCTAssertEqual(frames.first, WebSocketFrame(opcode: .pong, payload: Data("hb".utf8)), "ping 原样回 pong")
        XCTAssertEqual(closeCode(frames.last), 1000, "回关闭帧完成关闭握手")
        try await waitUntil("观众通道随之结束") { await toPhone.finished }
    }

    /// 握手请求后面紧跟着的字节随请求头一起读进来，不受消息上限管：多得装不进一条消息的，不升级、回 400。
    /// 正好装得下的照常升级（里面是什么由帧解码器去管）。
    func testBytesPiledBehindTheHandshakeAreCappedBeforeTheyReachTheFrameDecoder() async throws {
        let server = try makeServer(BrowserHTTPListener.Configuration(maxInboundMessage: 1024))
        let key = "AQIDBAUGBwgJCgsMDQ4PEA=="
        let handshake = WebSocketHandshake.upgradeRequest(
            host: host, path: "/stream", key: key, origin: "http://\(host)")
        let limit = 1024 + 14

        let tooMuch = try await withTimeout("HTTP 响应") {
            let transport = try await server.fabric.connect(to: Self.endpoint)
            try await transport.send(handshake + Data(repeating: 0x41, count: limit + 1))
            var received = Data()
            for await chunk in transport.incoming { received.append(chunk) }
            return received
        }
        XCTAssertTrue(String(decoding: tooMuch.prefix(12), as: UTF8.self).hasPrefix("HTTP/1.1 400"))
        let none = await server.viewers.count()
        XCTAssertEqual(none, 0, "没有升级成观众")

        // 正好到上限：照常升级。跟着的这一段是一条装满的掩码文本帧的开头（声明 1024 字节）加凑数的字节。
        let (transport, _) = try await rawWebSocket(server, appending: Data(repeating: 0x41, count: limit))
        try await waitUntil("观众通道") { await server.viewers.count() == 1 }
        await transport.close()
    }

    /// 对端只发 ping、不收数据：对 ping 的应答是在读循环里发的，会一直堵着。限时 10 秒，到点还没发出去就把
    /// 这条连接断开；发得出去的，定时器撤掉，不留在时间源上。
    func testAPongThatCannotBeSentInTimeDropsTheConnection() async throws {
        let clock = VirtualClock()
        let wire = ScriptedListener()
        let listener = BrowserHTTPListener(listener: wire, clock: clock)
        let viewer = StallableTransport()
        // 收尾先把这条卡着的连接关掉：用例中途败了的话它还卡着，监听口关的时候给它发关闭帧会一直等下去
        // （放弃的定时器挂在没人拨的虚拟时钟上），整个测试进程就挂在收尾里。
        addTeardownBlock {
            await viewer.close()
            await listener.close()
        }
        wire.accept(viewer)
        let key = "AQIDBAUGBwgJCgsMDQ4PEA=="
        viewer.deliver(
            WebSocketHandshake.upgradeRequest(host: host, path: "/stream", key: key, origin: "http://\(host)")
        )
        try await waitUntil("握手应答发出去了") { viewer.sent.count == 1 }
        XCTAssertEqual(clock.pendingCount, 0, "请求头读完，那个定时器撤了")

        // 发得出去的 pong：发完定时器就撤。
        let mask: [UInt8] = [9, 8, 7, 6]
        viewer.deliver(WebSocketFrame(opcode: .ping, payload: Data("a".utf8)).encoded(maskKey: mask))
        try await waitUntil("pong 发出去了") { viewer.sent.count == 2 }
        try await waitUntil("定时器撤了") { clock.pendingCount == 0 }
        XCTAssertFalse(viewer.isClosed)

        // 对端不收了：pong 堵着。差一毫秒不到 10 秒不动，满 10 秒断开。
        viewer.stall()
        viewer.deliver(WebSocketFrame(opcode: .ping, payload: Data("b".utf8)).encoded(maskKey: mask))
        try await waitUntil("给 pong 限时的定时器挂上了（挂着的：\(clock.pendingDelays)）") {
            clock.pendingDelays == [.seconds(10)]
        }
        clock.advance(by: .milliseconds(9999))
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertFalse(viewer.isClosed, "还没到 10 秒")
        clock.advance(by: .milliseconds(1))
        try await waitUntil("满 10 秒：断开") { viewer.isClosed }
    }

    func testProtocolViolationsCloseWithProperCode() async throws {
        let server = try makeServer(BrowserHTTPListener.Configuration(maxInboundMessage: 1024))

        // 客户端帧必须掩码（RFC 6455 §5.1）→ 1002。
        let (unmasked, rest1) = try await rawWebSocket(server)
        try await unmasked.send(WebSocketFrame(opcode: .text, payload: Data("x".utf8)).encoded())
        let frames1 = try await serverFrames(unmasked, initial: rest1)
        XCTAssertEqual(closeCode(frames1.last), 1002)

        // 超过入站上限 → 1009。
        let (big, rest2) = try await rawWebSocket(server)
        try await big.send(
            WebSocketFrame(opcode: .binary, payload: Data(count: 4096)).encoded(maskKey: [1, 1, 1, 1]))
        let frames2 = try await serverFrames(big, initial: rest2)
        XCTAssertEqual(closeCode(frames2.last), 1009)

        // 文本不是合法 UTF-8 → 1007。
        let (badText, rest3) = try await rawWebSocket(server)
        try await badText.send(
            WebSocketFrame(opcode: .text, payload: Data([0xC3, 0x28])).encoded(maskKey: [2, 2, 2, 2]))
        let frames3 = try await serverFrames(badText, initial: rest3)
        XCTAssertEqual(closeCode(frames3.last), 1007)
    }

    func testStreamPathRequiresAValidUpgrade() async throws {
        let server = try makeServer()
        let plain = try await get(server, "/stream")
        XCTAssertEqual(plain.status, 426)
        XCTAssertEqual(plain.headers["upgrade"], "websocket")

        let upgrade = "GET /stream HTTP/1.1\r\nHost: \(host)\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
        let oldVersion = try await request(
            server,
            upgrade + "Sec-WebSocket-Key: AQIDBAUGBwgJCgsMDQ4PEA==\r\nSec-WebSocket-Version: 8\r\n\r\n")
        XCTAssertEqual(oldVersion.status, 426)
        XCTAssertEqual(oldVersion.headers["sec-websocket-version"], "13", "告知支持的版本（RFC 6455 §4.4）")

        let badKey = try await request(
            server, upgrade + "Sec-WebSocket-Key: c2hvcnQ=\r\nSec-WebSocket-Version: 13\r\n\r\n")
        XCTAssertEqual(badKey.status, 400)
        let count = await server.viewers.count()
        XCTAssertEqual(count, 0, "握手没过就不产出观众")
    }

    // MARK: - 安全：同源 + 本地 Host

    func testRejectsCrossOriginWebSocket() async throws {
        let server = try makeServer()
        // 用户浏览器里的恶意网页去连局域网里的手机：Origin 是它自己的站点。
        do {
            _ = try await openWebSocket(server, origin: "http://evil.example")
            XCTFail("跨源 WebSocket 必须被拒")
        } catch let error as WebSocketError {
            XCTAssertEqual(error, .protocolViolation("握手被拒（状态 403）"))
        }
        do {
            _ = try await openWebSocket(server, origin: "null")  // file:// 或沙箱 iframe
            XCTFail("Origin: null 必须被拒")
        } catch is WebSocketError {}
        let count = await server.viewers.count()
        XCTAssertEqual(count, 0)

        // 同源（接收页自己发起）放行；https 页面连 wss 时 Origin 是 https://。
        let same = try await openWebSocket(server)
        await same.close()
        let secure = try await openWebSocket(server, origin: "https://\(host)")
        await secure.close()
        // 非浏览器客户端不带 Origin：放行（不在这层的威胁模型内）。
        let transport = try await server.fabric.connect(to: endpoint)
        let native = try await WebSocketClientChannel.connect(
            over: transport, host: host, origin: nil, random: DeterministicRandom())
        await native.close()
        try await waitUntil("三个合法连接都成了观众") { await server.viewers.count() == 3 }
    }

    func testRejectsForeignHostHeader() async throws {
        let server = try makeServer()
        // DNS 重绑定：攻击者域名解析到手机的局域网 IP，Host 是攻击者的域名（Origin 与之同源，能骗过同源检查）。
        let page = try await get(server, "/", host: "evil.example:8080")
        XCTAssertEqual(page.status, 403)
        do {
            _ = try await openWebSocket(server, origin: "http://evil.example:8080", host: "evil.example:8080")
            XCTFail("重绑定域名必须被拒")
        } catch is WebSocketError {}

        for allowed in [
            "10.0.0.5:8080", "172.20.10.1", "localhost:8080", "iphone.local:8080", "myphone:8080",
            "[fe80::1]:8080", "[::1]", "[2001:db8::1]:65535", "LOCALHOST:8080", "localhost:0080",
        ] {
            let response = try await get(server, "/", host: allowed)
            XCTAssertEqual(response.status, 200, allowed)
        }
        // 写法没毛病、但不是只在本地网络里才解析得到的名字：403。
        for denied in ["192.168.1.23.evil.example", "evil.com", "a.b.c.d", "evil.example:8080"] {
            let response = try await get(server, "/", host: denied)
            XCTAssertEqual(response.status, 403, denied)
        }
    }

    /// `Host` 没带、带了不止一个、写法不对：400。方括号里得真是 IPv6 字面量（早先 `[随便什么]` 一律放行），
    /// 方括号后面只能跟端口，端口得是 65535 以内的数字。
    func testAMissingRepeatedOrMalformedHostIsABadRequest() async throws {
        let server = try makeServer()
        let missing = try await request(server, "GET / HTTP/1.1\r\n\r\n")
        XCTAssertEqual(missing.status, 400, "没有 Host")
        // 同名的几行在请求头里是拿逗号拼起来的：两行都合法也不行，一行合法、一行是外面的域名更不行。
        for second in [host, "evil.example"] {
            let twice = try await request(
                server, "GET / HTTP/1.1\r\nHost: \(host)\r\nHost: \(second)\r\n\r\n")
            XCTAssertEqual(twice.status, 400, "两个 Host：\(second)")
        }
        for malformed in [
            "[evil.com]", "[]", "[::1", "[::1]evil.com", "[::1].evil.com", "[::1]x8080", "[::1]:",
            "[::1]:http",
            "[fe80::1%en0]", "a:b:c", "localhost:", "localhost:99999", "localhost:80a", "localhost:-1",
            "localhost:+80", ":8080", "exa mple", "10.0.0.5, evil.example",
        ] {
            let response = try await get(server, "/", host: malformed)
            XCTAssertEqual(response.status, 400, malformed)
        }
        // WebSocket 那一头走的是同一道检查。
        do {
            _ = try await openWebSocket(server, origin: "http://[evil.com]", host: "[evil.com]")
            XCTFail("方括号里不是 IPv6 字面量，必须被拒")
        } catch is WebSocketError {}
    }

    func testAdditionalHostsCanBeAllowed() async throws {
        let server = try makeServer(BrowserHTTPListener.Configuration(additionalHosts: ["cast.example.com"]))
        let response = try await get(server, "/", host: "cast.example.com:8080")
        XCTAssertEqual(response.status, 200)
    }

    // MARK: - 资源回收

    func testIdleConnectionIsClosedAfterHeadTimeout() async throws {
        let server = try makeServer(BrowserHTTPListener.Configuration(requestHeadTimeout: .seconds(10)))
        // 浏览器的预连接：连上来却一直不发请求。
        let idle = try await server.fabric.connect(to: endpoint)
        try await idle.send(Data("GET / HT".utf8))
        try await waitUntil("服务端挂上了读超时") { server.clock.pendingCount == 1 }
        server.clock.advance(by: .seconds(9))
        XCTAssertEqual(server.clock.pendingCount, 1, "还没到点")
        server.clock.advance(by: .seconds(2))
        try await withTimeout("到点后服务端关掉这条连接") {
            for await _ in idle.incoming {}
        }
    }

    func testCompletedRequestCancelsHeadTimeout() async throws {
        let server = try makeServer()
        let browser = try await openWebSocket(server)
        try await waitUntil("观众通道") { await server.viewers.count() == 1 }
        XCTAssertEqual(server.clock.pendingCount, 0, "请求头读完就撤销定时器")
        server.clock.advance(by: .seconds(60))
        let toBrowser = collect(browser)
        try await firstViewer(server).send(.binary(Data([1])))
        try await waitUntil("一分钟后 WebSocket 仍然活着") { await toBrowser.count() == 1 }
        await browser.close()
    }

    func testConnectionLimit() async throws {
        let server = try makeServer(BrowserHTTPListener.Configuration(maxConnections: 2))
        let first = try await openWebSocket(server)
        let second = try await openWebSocket(server)
        try await waitUntil("两个观众") { await server.viewers.count() == 2 }
        // 第三条超限：直接被关（握手等不到响应）。
        do {
            _ = try await openWebSocket(server)
            XCTFail("超过连接上限应被拒")
        } catch {}
        // 腾出位置后又能连。
        await first.close()
        try await waitUntil("旧连接回收后可以再连") {
            guard let again = try? await Self.openWebSocket(server) else { return false }
            await again.close()
            return true
        }
        await second.close()
    }

    func testCloseTellsViewersServerIsGoingAway() async throws {
        let server = try makeServer()
        let (transport, leftover) = try await rawWebSocket(server)
        try await waitUntil("观众通道") { await server.viewers.count() == 1 }
        await server.listener.close()
        let frames = try await serverFrames(transport, initial: leftover)
        XCTAssertEqual(closeCode(frames.last), 1001, "1001 = 服务端要走了；页面据此重连")
        try await waitUntil("观众流结束") { await server.viewers.finished }
        do {
            _ = try await server.fabric.connect(to: endpoint)
            XCTFail("关闭后不再接受连接")
        } catch {}
    }

    // MARK: - 整条 Sink 走真实协议栈

    func testSinkOverHTTPDeliversMediaAndTouch() async throws {
        let clock = VirtualClock()
        let fabric = InMemoryFabric(clock: clock)
        let env = RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: fabric)
        let sink = BrowserReceiverSink.http(port: 8080, bind: "192.168.1.23")
        var peers: [DiscoveredPeer] = []
        for await peer in sink.discover(env: env) { peers.append(peer) }
        let session = try await sink.connect(to: try XCTUnwrap(peers.first), env: env)
        addTeardownBlock { await session.teardown() }

        actor Inputs {
            private(set) var events: [InputEvent] = []
            func add(_ event: InputEvent) { events.append(event) }
            func touches() -> [TouchEvent] {
                events.compactMap { if case .touch(let touch) = $0 { return touch } else { return nil } }
            }
            func keyframeRequests() -> Int { events.filter { $0 == .keyframeRequest }.count }
        }
        let inputs = Inputs()
        Task { for await event in session.inputEvents { await inputs.add(event) } }

        // 「浏览器」先取页面，再连 WebSocket——和真浏览器的顺序一样。
        let page = try await VirtualHTTPClient.get(
            "/", host: host, over: try await fabric.connect(to: endpoint))
        XCTAssertEqual(page.status, 200)
        let channel = try await WebSocketClientChannel.connect(
            over: try await fabric.connect(to: endpoint), host: host, origin: "http://\(host)",
            random: DeterministicRandom())
        let browser = VirtualCarBrowser(channel: channel)
        await browser.start()
        await browser.sendReady(decoder: "mse")
        try await waitUntil("ready 引发关键帧请求") { await inputs.keyframeRequests() == 1 }

        let sps = Data([
            0x67, 0x42, 0xC0, 0x0A, 0xD9, 0x04, 0x7B, 0x01, 0x10, 0x00, 0x00, 0x03, 0x00, 0x10, 0x00, 0x00,
            0x03, 0x03, 0xC0, 0xF1, 0x22, 0x64, 0x80,
        ])
        let startCode = Data([0, 0, 0, 1])
        let key =
            startCode + sps + startCode + Data([0x68, 0xCB, 0x83, 0xCB, 0x20]) + startCode
            + Data([0x65, 0x88, 0x84])
        try await session.send(.video(VideoFrame(codec: .h264, annexB: key, ptsNanos: 0, keyframe: true)))
        try await session.send(
            .video(
                VideoFrame(
                    codec: .h264, annexB: startCode + Data([0x41, 0x9A, 0x38]), ptsNanos: 1, keyframe: false))
        )
        try await waitUntil("fMP4 经真实 WebSocket 帧到达") { await browser.fmp4FragmentCount() == 2 }
        let codec = await browser.formatCodec
        XCTAssertEqual(codec, "avc1.42C00A")
        let hello = await browser.helloReceived
        XCTAssertTrue(hello)

        await browser.sendTouch(id: 3, x: 0.25, y: 0.75)
        try await waitUntil("触控经真实 WebSocket 帧回传") { await inputs.touches().count == 1 }
        let touches = await inputs.touches()
        let touch = try XCTUnwrap(touches.first)
        XCTAssertEqual(touch.pointerID, 0, "浏览器触点 id 3 → 第一根手指 = 槽位 0")
        XCTAssertEqual(touch.point, NormalizedPoint(x: 0.25, y: 0.75))

        await session.teardown()
        try await waitUntil("teardown 关掉浏览器连接") { await browser.closed }
    }
}

/// 用例自己往里塞连接的监听口。
private final class ScriptedListener: TransportListener, @unchecked Sendable {
    let connections: AsyncStream<any Transport>
    private let continuation: AsyncStream<any Transport>.Continuation
    let port: UInt16 = 8080

    init() {
        var continuation: AsyncStream<any Transport>.Continuation!
        connections = AsyncStream { continuation = $0 }
        self.continuation = continuation
    }

    func accept(_ transport: any Transport) { continuation.yield(transport) }
    func close() async { continuation.finish() }
}

/// 用例摆布的连接：`deliver` 是对端发来的字节；`stall()` 之后的 `send` 卡住，直到连接被关。
private final class StallableTransport: Transport, @unchecked Sendable {
    let incoming: AsyncStream<Data>
    private let inbound: AsyncStream<Data>.Continuation
    private let lock = NSLock()
    private var frames: [Data] = []
    private var stalled = false
    private var closed = false
    private var parked: [CheckedContinuation<Void, Never>] = []

    init() {
        var continuation: AsyncStream<Data>.Continuation!
        incoming = AsyncStream { continuation = $0 }
        inbound = continuation
    }

    var peerAddress: String? { nil }
    var sent: [Data] { lock.withLock { frames } }
    var isClosed: Bool { lock.withLock { closed } }

    func deliver(_ data: Data) { inbound.yield(data) }
    func stall() { lock.withLock { stalled = true } }

    func send(_ data: Data) async throws {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let park = lock.withLock { () -> Bool in
                guard stalled, !closed else { return false }
                parked.append(continuation)
                return true
            }
            if !park { continuation.resume() }
        }
        try lock.withLock {
            if closed { throw TransportError.closed }
            frames.append(data)
        }
    }

    func close() async {
        let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            closed = true
            defer { parked = [] }
            return parked
        }
        inbound.finish()
        waiting.forEach { $0.resume() }
    }
}
