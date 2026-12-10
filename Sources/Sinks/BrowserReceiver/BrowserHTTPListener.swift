import CastLinkCore
import CastLinkPorts
import Foundation
import WebSocketCodec

/// 观众太久没有任何动静就当它已经不在了（`BrowserHTTPListener.Configuration.viewerSilence`）。
///
/// 设备关了机、走出了网络的观众不会发 FIN。画面静着、没什么要发给它的时候，谁也发现不了它没了：它一直算
/// 一位观众，给人看的「几位在看」跟着多算，跟屏出流时它还占着「该听的那一位」。所以监听口每隔 `pingEvery`
/// 向每位观众发一个 WebSocket ping——回 pong 的是浏览器的网络栈，不经页面的脚本，页面在后台、定时器被拖慢
/// 也照回——并看一眼：从它那儿收到上一样东西（pong、页面自己的消息都算）到现在满了 `closeAfter`，就关掉。
/// 每 `pingEvery` 才看一眼，所以是它最后一次有动静之后 `closeAfter` 到 `closeAfter + pingEvery` 之间关。
/// `closeAfter` 要比 `pingEvery` 大（对端得有工夫回上一个 ping）；不比它大的话每一眼都算「我们自己晚了」，谁也不关。
public struct BrowserViewerSilence: Sendable, Equatable {
    public var pingEvery: TimeSpan
    public var closeAfter: TimeSpan

    public init(pingEvery: TimeSpan, closeAfter: TimeSpan) {
        self.pingEvery = pingEvery
        self.closeAfter = closeAfter
    }

    /// 每 10 秒探一次，20 秒没动静就关。
    public static let standard = BrowserViewerSilence(pingEvery: .seconds(10), closeAfter: .seconds(20))
}

/// 浏览器接收端的真实监听口：在一个 `TransportListener`（TCP 字节流）上讲 HTTP/1.1 + WebSocket。
///
/// - `GET /`（及 `/index.html`）→ 发接收页 `BrowserReceiverPage`。
/// - `GET /stream` + WebSocket 升级 → 握手成功后产出一个 `BrowserChannel` 给会话层。
///
/// 只依赖 `Transport` 端口，所以同一份代码：iOS 上架在 `NWTransportFabric`，Linux/macOS 开发机架在
/// `PosixTransportFabric`，测试里架在内存传输——协议逻辑与平台 I/O 彻底分开（六边形）。
///
/// 安全：这个端口会把手机画面推出去、把触控收进来，所以只接受**同源**的 WebSocket（`Origin` 必须就是
/// 本服务自己），且 `Host` 必须是 IP 字面量/本地名字——挡住「用户浏览器里的任意网页偷连局域网里的手机」
/// 和 DNS 重绑定。没有 `Origin` 的非浏览器客户端不受此限。
///
/// 这两道防的是别的网页借用户的浏览器来连，**不防同一个网络里另一台设备直接打开地址**——那要靠
/// `Configuration.viewerAdmission`（按来源地址收连接，由组合根给；不给就谁都收）。它只分得出「从哪儿来」：
/// 共用的 Wi‑Fi 上分不出车机和旁人，那一层（口令，或者在手机上逐个放行）还没有做。
public final class BrowserHTTPListener: BrowserChannelListener, @unchecked Sendable {
    public struct Configuration: Sendable {
        /// 接收页 HTML。
        public var page: Data
        public var pageContentType: String
        /// WebSocket 端点路径。
        public var streamPath: String
        /// 请求头上限（字节）。
        public var maxRequestHead: Int
        /// 浏览器→手机的单条消息上限（只有 JSON 控制消息，很小）。
        public var maxInboundMessage: Int
        /// 同时在线的连接上限（含还在读请求头的）。
        public var maxConnections: Int
        /// 连上后多久内必须发完请求头；浏览器会开一些从不发请求的预连接，超时即回收。
        public var requestHeadTimeout: TimeSpan
        /// 除 IP 字面量与本地名字外，额外放行的 `Host`（不含端口，小写）。
        public var additionalHosts: Set<String>
        /// 连进来的连接收不收（见 `PeerAdmission`，现成的几道在 `PeerAdmissions` 里），给它对端的地址。
        /// 不收的当场关掉：一个字节都不读、不回，不占连接名额，记一笔 `browser.viewer.rejected`（有上限）。
        /// 不给（默认）就都收。
        public var viewerAdmission: PeerAdmission?
        /// 观众太久没动静就关掉（见 `BrowserViewerSilence`）。**默认不开，组合根要自己给**（App 和预览工具给的是
        /// `.standard`，有用例钉着）：闹钟挂在给进来的那只钟上，用例里的虚拟钟一拨就是几十秒，模拟的浏览器在
        /// 另一个任务里、来不及回，在线的观众会被错关——默认开着的话，所有带着观众拨钟的用例都得跟着改。
        public var viewerSilence: BrowserViewerSilence?

        public init(
            page: Data = Data(BrowserReceiverPage.html.utf8),
            pageContentType: String = BrowserReceiverPage.contentType,
            streamPath: String = "/stream",
            maxRequestHead: Int = 16 * 1024,
            maxInboundMessage: Int = 64 * 1024,
            maxConnections: Int = 32,
            requestHeadTimeout: TimeSpan = .seconds(10),
            additionalHosts: Set<String> = [],
            viewerAdmission: PeerAdmission? = nil,
            viewerSilence: BrowserViewerSilence? = nil
        ) {
            self.page = page
            self.pageContentType = pageContentType
            self.streamPath = streamPath
            self.maxRequestHead = maxRequestHead
            self.maxInboundMessage = maxInboundMessage
            self.maxConnections = maxConnections
            self.requestHeadTimeout = requestHeadTimeout
            self.additionalHosts = additionalHosts
            self.viewerAdmission = viewerAdmission
            self.viewerSilence = viewerSilence
        }
    }

    public let viewers: AsyncStream<any BrowserChannel>
    /// 实际监听端口（请求端口 0 时由系统分配）。
    public var port: UInt16 { transportListener.port }
    /// 底层监听口自己没了（系统报错或等网超时被回收）时的原因；还开着、或调用方自己关的是 nil。
    public var lost: TransportListenerLoss? { transportListener.lost }
    /// 至今因为来源不收（`Configuration.viewerAdmission`）关掉了几条连接。
    public var rejectedViewers: Int { gate.rejectedCounts["http"] ?? 0 }

    private let viewersContinuation: AsyncStream<any BrowserChannel>.Continuation
    private let transportListener: any TransportListener
    private let clock: any TimeSource
    private let configuration: Configuration
    private let gate: PeerAdmissionGate

    private let lock = NSLock()
    private var closed = false
    private var nextConnectionID = 0
    private var connections: [Int: any Transport] = [:]
    private var channels: [Int: WebSocketServerChannel] = [:]
    private var acceptTask: Task<Void, Never>?

    /// - Parameter notes: 被 `viewerAdmission` 拒掉的连接记到哪儿；不给就不记。
    public init(
        listener: any TransportListener, clock: any TimeSource,
        configuration: Configuration = Configuration(),
        notes: (any DiagnosticNotes)? = nil
    ) {
        self.transportListener = listener
        self.clock = clock
        self.configuration = configuration
        gate = PeerAdmissionGate(
            topic: "browser.viewer.rejected", admission: configuration.viewerAdmission, notes: notes)
        var continuation: AsyncStream<any BrowserChannel>.Continuation!
        self.viewers = AsyncStream { continuation = $0 }
        self.viewersContinuation = continuation
        let task = Task { [weak self] in
            for await transport in listener.connections {
                guard let self else {
                    await transport.close()
                    break
                }
                await self.accept(transport)
            }
            self?.listenerConnectionsEnded()
        }
        lock.withLock { acceptTask = task }
    }

    /// 底层监听口的连接流自行结束（如后台挂起后监听口被系统回收）：结束观众流让会话层得知，不静默滞留。
    private func listenerConnectionsEnded() {
        let shouldFinish = lock.withLock { !closed }
        if shouldFinish { viewersContinuation.finish() }
    }

    public func close() async {
        let (task, openChannels, openConnections) = lock.withLock {
            () -> (Task<Void, Never>?, [WebSocketServerChannel], [any Transport]) in
            closed = true
            let snapshot = (acceptTask, Array(channels.values), Array(connections.values))
            acceptTask = nil
            return snapshot
        }
        task?.cancel()
        await transportListener.close()
        // 接听循环走完再往下：已经到了、还没轮到的连接它各自关掉（这时已经标了「关了」，不会再登记新的）。
        await task?.value
        // 各连接并发关：收不动数据的观众那里，关闭帧要等到超时才放弃，不能让别的连接排在它后面。
        await withTaskGroup(of: Void.self) { group in
            for channel in openChannels {
                group.addTask { await channel.close(code: 1001, reason: "server going away") }
            }
        }
        for transport in openConnections { await transport.close() }
        viewersContinuation.finish()
    }

    // MARK: - 连接处理

    private func accept(_ transport: any Transport) async {
        // 来源不收的：不登记（不占名额）、不读、不回，关掉。
        guard gate.admits(transport, on: "http") else {
            await transport.close()
            return
        }
        let id: Int? = lock.withLock {
            guard !closed, connections.count < configuration.maxConnections else { return nil }
            nextConnectionID += 1
            connections[nextConnectionID] = transport
            return nextConnectionID
        }
        guard let id else {
            await transport.close()
            return
        }
        Task { [weak self] in
            await self?.serve(transport, id: id)
            self?.lock.withLock {
                self?.connections[id] = nil
                self?.channels[id] = nil
            }
        }
    }

    private func serve(_ transport: any Transport, id: Int) async {
        // 请求头读取超时：到点还没读完就关连接（读循环随之结束）。
        let headDone = HeadDeadline()
        let timeout = clock.schedule(after: configuration.requestHeadTimeout) {
            if headDone.expire() { Task { await transport.close() } }
        }

        var buffer = Data()
        var iterator = transport.incoming.makeAsyncIterator()
        var parsed: (head: HTTPRequestHead, consumed: Int)?
        while parsed == nil {
            do {
                parsed = try HTTPRequestHead.parse(buffer, maxBytes: configuration.maxRequestHead)
            } catch HTTPParseError.tooLarge {
                timeout.cancel()
                return await respond(transport, status: 431, reason: "Request Header Fields Too Large")
            } catch {
                timeout.cancel()
                return await respond(transport, status: 400, reason: "Bad Request")
            }
            if parsed != nil { break }
            guard let chunk = await iterator.next() else {
                timeout.cancel()
                await transport.close()
                return
            }
            buffer.append(chunk)
        }
        timeout.cancel()
        guard headDone.complete(), let parsed else { return }  // 已超时：连接正在被关

        let request = parsed.head
        // `Host` 没带、带了不止一个、写法不对：400（RFC 9112 §3.2 要求这三种都拒）。写法对、但不是只在本地网络里
        // 才解析得到的名字：403。
        let hosts = request.fields.filter { $0.name.lowercased() == "host" }
        guard hosts.count == 1, let host = Self.splitHost(hosts[0].value) else {
            return await respond(transport, status: 400, reason: "Bad Request", text: "Host 缺失或不合法")
        }
        guard isAllowedHost(host.name) else {
            return await respond(transport, status: 403, reason: "Forbidden", text: "Host 不被接受")
        }

        if request.path == configuration.streamPath {
            // 握手请求后面紧跟着的字节。浏览器拿到 101 之前不会发帧，正常是空的；多得装不进一条消息的不往
            // 解码器里送（这一块是随请求头一起读进来的，不受消息上限管）。
            let leftover = Data(buffer.dropFirst(parsed.consumed))
            guard leftover.count <= configuration.maxInboundMessage + Self.maxFrameHeader else {
                return await respond(transport, status: 400, reason: "Bad Request", text: "握手之后跟着的数据太多")
            }
            await upgrade(transport, id: id, request: request, leftover: leftover, iterator: &iterator)
            return
        }
        guard request.method == "GET" || request.method == "HEAD" else {
            return await respond(
                transport, status: 405, reason: "Method Not Allowed", headers: [("Allow", "GET, HEAD")])
        }
        guard request.path == "/" || request.path == "/index.html" else {
            return await respond(transport, status: 404, reason: "Not Found", text: "没有这个页面")
        }
        let response = HTTPResponse.build(
            status: 200, reason: "OK",
            headers: [
                ("Content-Type", configuration.pageContentType),
                // 页面随 App 版本变，别让车机浏览器缓存旧版。
                ("Cache-Control", "no-store"),
                ("X-Content-Type-Options", "nosniff"),
                // 不让别的页面把接收页嵌进框里：同一个网络里的页面嵌了它、盖一层东西引人去点，点到的是
                // 回注给手机的触控。两个头说的是同一件事，老浏览器只认前一个。
                ("X-Frame-Options", "DENY"),
                ("Content-Security-Policy", "frame-ancestors 'none'"),
                // 接收页的地址就是手机在局域网里的地址，别带给页面之外的任何地方。
                ("Referrer-Policy", "no-referrer"),
            ],
            body: configuration.page, includeBody: request.method == "GET")
        try? await transport.send(response)
        await transport.close()
    }

    private func upgrade(
        _ transport: any Transport, id: Int, request: HTTPRequestHead, leftover: Data,
        iterator: inout AsyncStream<Data>.Iterator
    ) async {
        let key: String
        switch WebSocketHandshake.validateUpgrade(request) {
        case .success(let value):
            key = value
        case .failure(.methodNotAllowed):
            return await respond(
                transport, status: 405, reason: "Method Not Allowed", headers: [("Allow", "GET")])
        case .failure(.httpVersionTooOld):
            return await respond(transport, status: 400, reason: "Bad Request", text: "WebSocket 需要 HTTP/1.1")
        case .failure(.notAnUpgrade):
            return await respond(
                transport, status: 426, reason: "Upgrade Required", headers: [("Upgrade", "websocket")],
                text: "此端点只接受 WebSocket")
        case .failure(.unsupportedVersion):
            return await respond(
                transport, status: 426, reason: "Upgrade Required",
                headers: [("Upgrade", "websocket"), ("Sec-WebSocket-Version", "13")])
        case .failure(.badKey):
            return await respond(transport, status: 400, reason: "Bad Request", text: "Sec-WebSocket-Key 非法")
        }
        guard isSameOrigin(origin: request.header("Origin"), host: request.header("Host")) else {
            return await respond(transport, status: 403, reason: "Forbidden", text: "只接受同源的 WebSocket")
        }

        let channel = WebSocketServerChannel(
            transport: transport, clock: clock, silence: configuration.viewerSilence)
        let admitted = lock.withLock { () -> Bool in
            guard !closed else { return false }
            channels[id] = channel
            return true
        }
        guard admitted else {
            await transport.close()
            return
        }
        do {
            try await transport.send(WebSocketHandshake.acceptResponse(forKey: key))
        } catch {
            await transport.close()
            return
        }
        viewersContinuation.yield(channel)
        await channel.run(
            initial: leftover, iterator: &iterator, maxMessage: configuration.maxInboundMessage)
    }

    private func respond(
        _ transport: any Transport, status: Int, reason: String, headers: [(String, String)] = [],
        text: String? = nil
    ) async {
        var allHeaders = headers
        if text != nil { allHeaders.append(("Content-Type", "text/plain; charset=utf-8")) }
        try? await transport.send(
            HTTPResponse.build(
                status: status, reason: reason, headers: allHeaders, body: Data((text ?? "").utf8)))
        await transport.close()
    }

    // MARK: - Host / Origin 校验

    /// 一帧 WebSocket 的头最长这么多字节（2 + 8 字节长度 + 4 字节掩码）。
    static let maxFrameHeader = 14

    /// 把 `Host` 的值拆成主机名（小写；IPv6 字面量保留方括号）和端口，按 `uri-host [ ":" port ]`
    /// （RFC 9110 §7.2）。写法不对的是 nil：空的；带空白或逗号的；方括号没合上、里面不是 IPv6 字面量、
    /// 后面跟着端口以外的东西的；不带方括号却有不止一个冒号的；端口不全是数字、是空的或者超过 65535 的。
    ///
    /// 早先只是「去掉端口」：`[随便什么]` 一律当成 IPv6 字面量放行，方括号后面跟着什么也不看。
    static func splitHost(_ hostHeader: String) -> (name: String, port: UInt16?)? {
        let value = hostHeader.trimmingCharacters(in: .whitespaces).lowercased()
        guard !value.isEmpty, !value.contains(where: { $0 == "," || $0.isWhitespace }) else { return nil }
        let name: Substring
        var portText: Substring?
        if value.hasPrefix("[") {
            guard let close = value.firstIndex(of: "]") else { return nil }
            name = value[...close]
            guard PeerAddress.ipv6Groups(String(name.dropFirst().dropLast())) != nil else { return nil }
            let rest = value[value.index(after: close)...]
            if !rest.isEmpty {
                guard rest.hasPrefix(":") else { return nil }
                portText = rest.dropFirst()
            }
        } else if let colon = value.firstIndex(of: ":") {
            name = value[..<colon]
            portText = value[value.index(after: colon)...]
        } else {
            name = value[...]
        }
        guard !name.isEmpty else { return nil }
        guard let portText else { return (String(name), nil) }
        // 只认数字（`UInt16("+80")` 是读得出来的，那不是端口的写法）；空的、超过 65535 的读不出来。
        guard portText.allSatisfy({ $0.isASCII && $0.isNumber }), let port = UInt16(portText) else {
            return nil
        }
        return (String(name), port)
    }

    /// 只认不可能被外网 DNS 指过来的名字：IP 字面量、`localhost`、单标签主机名、
    /// 以及专用于本地网络的后缀（mDNS `.local`、RFC 8375 `.home.arpa`、`.lan`、`.internal`）。
    /// 给的是 `splitHost` 拆出来的主机名。
    func isAllowedHost(_ host: String) -> Bool {
        if configuration.additionalHosts.contains(host) { return true }
        // 方括号里是不是 IPv6 字面量，拆的时候已经验过。
        if host.hasPrefix("[") { return true }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        if labels.count == 4, labels.allSatisfy({ UInt8($0) != nil }) { return true }
        guard !host.isEmpty,
            host.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == ".") })
        else { return false }
        if labels.count == 1 { return true }
        return [".local", ".lan", ".home.arpa", ".internal"].contains { host.hasSuffix($0) }
    }

    /// 浏览器发起的 WebSocket 都带 `Origin`：必须是 `http(s)://` + 本请求的 `Host`。不带则放行。
    func isSameOrigin(origin: String?, host: String?) -> Bool {
        guard let origin = origin?.trimmingCharacters(in: .whitespaces).lowercased() else { return true }
        guard let host = host?.trimmingCharacters(in: .whitespaces).lowercased() else { return false }
        return origin == "http://" + host || origin == "https://" + host
    }
}

/// 「请求头读完」与「读超时」二选一的仲裁：谁先到谁生效。
private final class HeadDeadline: @unchecked Sendable {
    private let lock = NSLock()
    private var settled = false

    /// 超时回调调用：若请求头还没读完，返回 true（应关连接）。
    func expire() -> Bool {
        lock.withLock {
            guard !settled else { return false }
            settled = true
            return true
        }
    }

    /// 读完请求头时调用：若尚未超时返回 true（继续处理请求）。
    func complete() -> Bool {
        lock.withLock {
            guard !settled else { return false }
            settled = true
            return true
        }
    }
}

/// 服务端 WebSocket 连接 → `BrowserChannel`：文本/二进制消息双向收发，自动应答 ping、完成关闭握手；给了
/// `silence` 的话还自己发 ping、对端太久没动静就关掉（`BrowserViewerSilence`）。
final class WebSocketServerChannel: BrowserChannel, @unchecked Sendable {
    let incoming: AsyncStream<BrowserMessage>
    private let continuation: AsyncStream<BrowserMessage>.Continuation
    private let transport: any Transport
    private let clock: any TimeSource
    private let silence: BrowserViewerSilence?
    private let lock = NSLock()
    private var closeSent = false
    // 盯「对端还有没有动静」的几样，都在 `lock` 里。
    /// 最后一次从对端收到东西的时刻（收到什么都算）。
    private var lastHeard: Instant
    /// 上一次看的时刻。
    private var lastLook: Instant
    /// 挂着的那只闹钟，和它是第几只（到点的那只自己挂下一只；晚一步登记的旧闹钟不盖掉新的）。
    private var silenceTimer: (any CancelToken)?
    private var silenceTimerSerial = 0
    private var silenceTimersArmed = 0
    /// 发出去的 ping 还没写完（对端收得慢时会卡很久）：这期间不再发第二个。
    private var pingInFlight = false
    /// 读循环走完了：不再挂闹钟。
    private var readEnded = false
    /// 是因为太久没动静被我们关的。
    private var silent = false

    /// 关闭帧最多等这么久发出去。对端不收数据时它会一直堵在前面的数据后头，不能让关连接也跟着等。
    static let closeFrameTimeout: TimeSpan = .seconds(1)
    /// 对 ping 的应答最多等这么久发出去，到点还没发出去就断开。应答是在读循环里发的：对端只发 ping、不收
    /// 数据的话，这一下会一直堵着，读循环跟着停在这里，谁也不会来清它。和「观众这么久收不动数据就清掉」
    /// 是同一个数（`ViewerCongestionGate.stalledTimeoutMicros`）。
    static let pongTimeout: TimeSpan = .seconds(10)

    init(transport: any Transport, clock: any TimeSource, silence: BrowserViewerSilence? = nil) {
        self.transport = transport
        self.clock = clock
        self.silence = silence
        let now = clock.now()
        lastHeard = now
        lastLook = now
        var continuation: AsyncStream<BrowserMessage>.Continuation!
        self.incoming = AsyncStream { continuation = $0 }
        self.continuation = continuation
    }

    func send(_ message: BrowserMessage) async throws {
        guard !lock.withLock({ closeSent }) else { throw TransportError.closed }
        let frame: WebSocketFrame
        switch message {
        case .text(let data): frame = WebSocketFrame(opcode: .text, payload: data)
        case .binary(let data): frame = WebSocketFrame(opcode: .binary, payload: data)
        }
        try await transport.send(frame.encoded())  // 服务端帧不掩码；整帧一次发出，不会与别的帧交错
    }

    /// 立即断开，不发关闭帧。用于清掉收不动数据的观众——给它发关闭帧同样会被堵在后面。
    func close() async {
        lock.withLock { closeSent = true }
        await transport.close()
    }

    /// 发关闭帧（只发一次）并关连接。
    func close(code: UInt16, reason: String = "") async {
        let first = lock.withLock { () -> Bool in
            guard !closeSent else { return false }
            closeSent = true
            return true
        }
        if first {
            let transport = self.transport
            let giveUp = clock.schedule(after: Self.closeFrameTimeout) { Task { await transport.close() } }
            try? await transport.send(WebSocketFrame.close(code: code, reason: reason).encoded())
            giveUp.cancel()
        }
        await transport.close()
    }

    var wentSilent: Bool { lock.withLock { silent } }
    /// 最后一次从对端收到东西的时刻。
    var lastHeardAt: Instant { lock.withLock { lastHeard } }
    /// 发出去的那个 ping 还没写完（写完之前到点的那一眼不发下一个，见 `lookForSilence`）。用例拨钟之前看它。
    var pingIsInFlight: Bool { lock.withLock { pingInFlight } }

    /// 从对端收到了东西（什么都算）。
    private func heard() {
        guard silence != nil else { return }
        let now = clock.now()
        lock.withLock { lastHeard = now }
    }

    /// 挂下一只闹钟：`pingEvery` 之后看一眼对端还有没有动静。
    private func watchForSilence() {
        guard let silence else { return }
        let serial = lock.withLock { () -> Int in
            silenceTimersArmed += 1
            return silenceTimersArmed
        }
        let token = clock.schedule(after: silence.pingEvery) { [weak self] in self?.lookForSilence() }
        let stale = lock.withLock { () -> Bool in
            // 读循环已经走完、已经在关了：这只不要。它已经到过点、挂上了后面那只的（钟被别的线程拨的时候），
            // 也不拿它盖掉后面那只。
            if readEnded || closeSent || serial < silenceTimerSerial { return true }
            silenceTimer = token
            silenceTimerSerial = serial
            return false
        }
        if stale { token.cancel() }
    }

    /// 闹钟到点：太久没动静就关；不然发一个 ping，挂下一只。
    private func lookForSilence() {
        guard let silence else { return }
        enum Step { case stop, close, ping, wait }
        let now = clock.now()
        let step = lock.withLock { () -> Step in
            guard !readEnded, !closeSent else { return .stop }
            // 这一眼离上一眼已经满了 `closeAfter`：是我们自己停过（进程被系统挂起过），不是对端没动静——它就算
            // 把上一个 ping 当场回了，到这一眼也会被算成「满 `closeAfter` 没动静」，而它回的东西可能还没轮到读。
            // 从现在重新算。反过来，没晚到这个地步的一眼里，回了上一个 ping 的对端一定不会被关。
            if now.nanos - lastLook.nanos >= silence.closeAfter.nanos { lastHeard = now }
            lastLook = now
            if now.nanos - lastHeard.nanos >= silence.closeAfter.nanos {
                silent = true
                return .close
            }
            if pingInFlight { return .wait }
            pingInFlight = true
            return .ping
        }
        switch step {
        case .stop:
            return
        case .close:
            // 不发关闭帧：对端多半已经不在，发了也是堵着。
            Task { await self.close() }
            return
        case .ping:
            let transport = self.transport
            Task { [weak self] in
                try? await transport.send(WebSocketFrame(opcode: .ping).encoded())
                self?.pingWritten()
            }
        case .wait:
            break
        }
        watchForSilence()
    }

    private func pingWritten() {
        lock.withLock { pingInFlight = false }
    }

    /// 读循环走完：撤掉挂着的闹钟，不再挂。
    private func stopWatching() {
        let token = lock.withLock { () -> (any CancelToken)? in
            readEnded = true
            let token = silenceTimer
            silenceTimer = nil
            return token
        }
        token?.cancel()
    }

    /// 读循环：直到对端关闭/出错。`initial` 是随握手一起到达、已读进缓冲的字节。
    func run(initial: Data, iterator: inout AsyncStream<Data>.Iterator, maxMessage: Int) async {
        var decoder = WebSocketFrameDecoder(role: .server, maxPayload: maxMessage)
        var assembler = WebSocketMessageAssembler(maxMessage: maxMessage)
        decoder.append(initial)
        watchForSilence()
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
                        let transport = self.transport
                        let giveUp = clock.schedule(after: Self.pongTimeout) {
                            Task { await transport.close() }
                        }
                        try? await transport.send(WebSocketFrame(opcode: .pong, payload: payload).encoded())
                        giveUp.cancel()
                    case .pong:
                        break
                    case .close(let code, _):
                        await close(code: code ?? 1000)  // 回一个关闭帧完成握手
                        break reading
                    }
                }
                guard let chunk = await iterator.next() else { break }
                heard()
                decoder.append(chunk)
            }
        } catch let error as WebSocketError {
            await close(code: error.closeCode)
        } catch {
            await close(code: 1011)
        }
        stopWatching()
        continuation.finish()
        await transport.close()
    }
}
