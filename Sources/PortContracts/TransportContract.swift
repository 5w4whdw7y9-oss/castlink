#if canImport(Glibc) || canImport(Musl) || canImport(Darwin)
import CastLinkPorts
import Foundation

/// 传输端口（`TransportFabric` + `Transport` + `TransportListener`）在**真实 TCP** 上的契约。
/// 每个函数验一条条款，对任何走系统网络栈的适配器都能跑（BSD socket、Network.framework）。
///
/// 条款来自两个适配器在 macOS 与 Linux 上的实测：
/// 每一条都是某个适配器真的违反过、或者上层真的依赖着的行为。一部分条款要一个「不配合的对端」
/// （不读数据、带着未读数据直接关），用裸 BSD 套接字扮演，所以这套契约不适用于内存仿真。
public enum TransportContract {
    public struct Setup: Sendable {
        /// 被测的 fabric。
        public var fabric: any TransportFabric
        /// 连接超时配得很短的同类 fabric，「对端不应答」那条用它，免得等默认的十几秒。
        public var quickConnectFabric: any TransportFabric
        /// `quickConnectFabric` 的连接必须在这么多秒内失败。
        public var quickConnectLimit: Double
        /// 对端不读数据、send 停滞之后，send 必须在这么多秒内失败。
        public var sendStallLimit: Double
        /// 本端 close 之后对端还在发：对端的发送必须在这么多秒内失败（连接被回收）。
        public var reclaimLimit: Double
        /// 「反复建连、关闭」那条在同一个监听口上建多少条连接。
        public var churnConnections: Int
        /// 本机一个非回环的 IPv4 地址；没有则「只绑指定地址」那条验不了。
        public var lanAddress: String?
        /// 一般步骤（建连、读数据、关闭）的等待上限，秒。
        public var patience: Double
        /// 连接超时与发送停滞时限都配得很长（几十秒）的同类 fabric，「取消」那几条用它：
        /// 这样被取消的调用很快返回，只可能是因为取消生效了，不会是它自己的时限到了。没有则那几条验不了。
        public var patientFabric: (any TransportFabric)?
        /// 调用方的任务被取消之后，挂起的 connect / send 必须在这么多秒内返回。
        public var cancelLimit: Double
        /// 这种适配器说得出「连接是我们自己因为发送卡住判死的、卡了多久」（`Transport.sendStalledMillis`）。
        /// 真的套接字适配器是 true；说不出的留 false，那一条就不查这一项。
        public var reportsSendStall: Bool
        /// 这种适配器说得出「上一次没连上是因为什么」（`TransportConnector.lastConnectFailure`）。真的套接字
        /// 适配器是 true；说不出的留 false，那几条就不查这一项。
        public var reportsConnectFailure: Bool

        public init(
            fabric: any TransportFabric, quickConnectFabric: any TransportFabric, quickConnectLimit: Double,
            sendStallLimit: Double, reclaimLimit: Double = 12, churnConnections: Int = 1000,
            lanAddress: String?,
            patience: Double = 10, patientFabric: (any TransportFabric)? = nil, cancelLimit: Double = 1,
            reportsSendStall: Bool = false, reportsConnectFailure: Bool = false
        ) {
            self.fabric = fabric
            self.quickConnectFabric = quickConnectFabric
            self.quickConnectLimit = quickConnectLimit
            self.sendStallLimit = sendStallLimit
            self.reclaimLimit = reclaimLimit
            self.churnConnections = churnConnections
            self.lanAddress = lanAddress
            self.patience = patience
            self.patientFabric = patientFabric
            self.cancelLimit = cancelLimit
            self.reportsSendStall = reportsSendStall
            self.reportsConnectFailure = reportsConnectFailure
        }
    }

    /// 全部条款，带名字；没有测试框架的运行器可以直接遍历。
    public static let clauses: [(name: String, run: @Sendable (Setup) async throws -> Void)] = [
        ("listen(端口 0) 返回时 port 已是实际端口", listenReportsTheRealPortImmediately),
        ("字节双向流动", bytesFlowBothWays),
        ("close 之前发出的数据全部送达，然后才是流结束", dataSentBeforeCloseIsDelivered),
        ("并发 send 互不交错", concurrentSendsDoNotInterleave),
        ("本端 close 后对端的入站流结束", closeEndsThePeerStream),
        ("本端 close 后再 send 抛 closed", sendAfterCloseThrowsClosed),
        ("本端 close 后自己的入站流结束", closeEndsOwnStream),
        ("连到没人监听的端口抛 refused", connectToClosedPortIsRefused),
        ("没连上的原因只说上一次的，连上了就不再说", connectFailureIsForgottenOnceConnected),
        ("端口已被占用时 listen 同步抛 addressInUse", listenOnBusyPortThrows),
        ("listener.close() 返回时端口已释放，可立即重新监听", listenerCloseReleasesThePort),
        ("listener.close() 后连接流结束", listenerCloseEndsTheConnectionStream),
        ("listener.close() 时没被取走的连接由监听口关掉", listenerCloseDropsUntakenConnections),
        ("格式不对的端点被拒绝", malformedEndpointsAreRejected),
        ("listen 只绑端点里指定的地址", listenBindsOnlyTheGivenAddress),
        ("IPv6 字面量端点可监听、可连接", ipv6LoopbackWorks),
        ("对端不应答时 connect 限时失败", connectToSilentPeerTimesOut),
        ("对端不读数据时 send 限时失败", sendToStalledPeerFailsInBoundedTime),
        ("本端已 close、对端仍不停发：连接限时回收", closedConnectionIsReclaimedWhilePeerKeepsSending),
        ("关闭方有未读的入站数据时，它发出的数据仍全部送达", unreadInboundDoesNotLoseOutbound),
        ("send 挂起期间对端复位：send 抛错", resetDuringPendingSendFailsTheSend),
        ("对端结束发送（半关）后入站流结束、send 抛 closed", peerHalfCloseEndsTheConnection),
        ("空闲时对端复位：入站流结束、send 抛 closed", idleResetEndsTheConnection),
        ("关闭与收发同时发生：各方都有始有终", closeRacingWithTrafficSettles),
        ("反复建连、关闭之后描述符与线程都不增长", churnDoesNotLeak),
        ("描述符用光时 connect 与 listen 抛错，腾出来之后恢复正常", descriptorExhaustionIsSurvivable),
        ("任务被取消：等对端应答的 connect 很快返回", cancelledConnectReturnsPromptly),
        ("任务被取消：停滞的 send 很快返回，连接随之作废", cancelledStalledSendReturnsPromptly),
        ("喊停之后马上再来：同一端口立刻能重新监听并接到连接", stopThenRestartOnTheSamePort),
        ("close() 时有 send 卡着：那次 send 很快抛错，不拖到停滞时限", closeFailsAStalledSendPromptly),
        ("连接报出对端的地址", connectionsReportThePeerAddress),
        ("接进来的连接按接进来的先后编号，不同监听口上的排在同一个先后里", acceptedConnectionsAreNumberedInOrder),
    ]

    // MARK: 条款

    public static func listenReportsTheRealPortImmediately(_ setup: Setup) async throws {
        try await clause(setup) {
            let listener = try setup.fabric.listen(on: TransportEndpoint("127.0.0.1:0"))
            let immediate = listener.port
            let eventual = await settledPort(of: listener)
            await close(listener)
            try require(immediate > 0, "listen() 返回时 port 是 0，之后才变成 \(eventual)；上层拿到的端口不能是 0")
        }
    }

    public static func bytesFlowBothWays(_ setup: Setup) async throws {
        try await clause(setup) {
            try await withPair(setup) { pair in
                try await pair.client.send(Data("ping from client".utf8))
                let atServer = try await read(pair.server, count: 16, setup)
                try await pair.server.send(Data("pong from server".utf8))
                let atClient = try await read(pair.client, count: 16, setup)
                try require(atServer == Data("ping from client".utf8), "服务端收到的内容不对（\(atServer.count) 字节）")
                try require(atClient == Data("pong from server".utf8), "客户端收到的内容不对（\(atClient.count) 字节）")
            }
        }
    }

    /// 3 MB：比套接字缓冲大得多，close 时必然还有数据没发完。
    public static func dataSentBeforeCloseIsDelivered(_ setup: Setup) async throws {
        try await clause(setup) {
            try await withPair(setup) { pair in
                let payload = randomData(3 * 1024 * 1024)
                let client = pair.client
                async let received = readToEnd(client, setup, seconds: 30)
                try await pair.server.send(payload)
                await pair.server.close()
                let delivered = try await received
                try require(delivered == payload, "发出 \(payload.count) 字节，对端在流结束前只收到 \(delivered.count) 字节")
            }
        }
    }

    /// 8 个任务各发 256 KB 的同一种字节：收到的流里每一块必须整块是同一种字节。
    public static func concurrentSendsDoNotInterleave(_ setup: Setup) async throws {
        try await clause(setup) {
            try await withPair(setup) { pair in
                let blockSize = 256 * 1024
                let senders = 8
                let server = pair.server
                let client = pair.client
                async let received = read(server, count: blockSize * senders, setup, seconds: 30)
                try await withThrowingTaskGroup(of: Void.self) { group in
                    for id in 0..<senders {
                        group.addTask {
                            try await client.send(Data(repeating: UInt8(id + 1), count: blockSize))
                        }
                    }
                    try await group.waitForAll()
                }
                let stream = try await received
                try require(
                    stream.count == blockSize * senders, "应收 \(blockSize * senders) 字节，实收 \(stream.count)")
                var seen = Set<UInt8>()
                for block in 0..<senders {
                    let slice = stream[(block * blockSize)..<((block + 1) * blockSize)]
                    guard let first = slice.first, slice.allSatisfy({ $0 == first }) else {
                        throw ContractViolation("第 \(block) 块里混进了别的 send 的字节")
                    }
                    seen.insert(first)
                }
                try require(seen.count == senders, "有的 send 没有完整出现一次")
            }
        }
    }

    public static func closeEndsThePeerStream(_ setup: Setup) async throws {
        try await clause(setup) {
            try await withPair(setup) { pair in
                await pair.client.close()
                let rest = try await readToEnd(pair.server, setup)
                try require(rest.isEmpty, "对端在流结束前多收到 \(rest.count) 字节")
            }
        }
    }

    public static func sendAfterCloseThrowsClosed(_ setup: Setup) async throws {
        try await clause(setup) {
            try await withPair(setup) { pair in
                await pair.client.close()
                let client = pair.client
                do {
                    try await within(5, "close 之后的 send") { try await client.send(Data([1])) }
                } catch let error as TransportError {
                    try require(error == .closed, "close 之后的 send 抛的是 TransportError.\(error)，应为 closed")
                    return
                } catch let error as ContractTimeout {
                    throw ContractViolation("close 之后的 send 既不成功也不抛错：\(error)")
                } catch {
                    throw ContractViolation("close 之后的 send 抛的不是 TransportError：\(error)")
                }
                throw ContractViolation("close 之后的 send 没有抛错")
            }
        }
    }

    public static func closeEndsOwnStream(_ setup: Setup) async throws {
        try await clause(setup) {
            try await withPair(setup) { pair in
                await pair.client.close()
                let rest = try await readToEnd(pair.client, setup)
                try require(rest.isEmpty, "自己 close 之后还读到 \(rest.count) 字节")
            }
        }
    }

    public static func connectToClosedPortIsRefused(_ setup: Setup) async throws {
        try await clause(setup) {
            guard let port = RawTCPPeer.closedPort() else { throw ContractNotApplicable("拿不到一个空闲的回环端口") }
            let fabric = setup.fabric
            let endpoint = TransportEndpoint("127.0.0.1:\(port)")
            do {
                let transport = try await within(15, "连到没人监听的端口") {
                    try await fabric.connect(to: endpoint)
                }
                await close(transport)
            } catch let error as TransportError {
                try require(error == .refused, "抛的是 TransportError.\(error)，应为 refused")
                if setup.reportsConnectFailure {
                    // 上层只看得到 refused；「对面明确拒了」和「到不了」要靠这一句分开。
                    let failure = fabric.lastConnectFailure(to: endpoint)
                    try require(
                        failure == .system(ECONNREFUSED),
                        "没连上的原因说的是 \(describe(failure))，应为 refused / \(ECONNREFUSED)")
                    try require(
                        fabric.lastConnectFailure(to: TransportEndpoint("127.0.0.1:1")) == nil,
                        "没连过的端点也说得出没连上的原因")
                }
                return
            } catch let error as ContractTimeout {
                throw ContractViolation("connect 既不成功也不失败：\(error)")
            } catch {
                throw ContractViolation("抛的不是 TransportError：\(error)")
            }
            throw ContractViolation("连到没人监听的端口居然成功了")
        }
    }

    /// 「上一次没连上的原因」只说上一次的：后来连上了，就不再说。不然一台车机拒过一次，之后每一笔记录都带着它。
    public static func connectFailureIsForgottenOnceConnected(_ setup: Setup) async throws {
        guard setup.reportsConnectFailure else {
            throw ContractNotApplicable("这种适配器说不出没连上的原因")
        }
        try await clause(setup) {
            guard let port = RawTCPPeer.closedPort() else { throw ContractNotApplicable("拿不到一个空闲的回环端口") }
            let fabric = setup.fabric
            let endpoint = TransportEndpoint("127.0.0.1:\(port)")
            do {
                let transport = try await within(15, "连到没人监听的端口") { try await fabric.connect(to: endpoint) }
                await close(transport)
                throw ContractViolation("连到没人监听的端口居然成功了")
            } catch is TransportError {
            }
            try require(fabric.lastConnectFailure(to: endpoint) != nil, "没连上之后说不出原因")
            let listener: any TransportListener
            do {
                listener = try fabric.listen(on: endpoint)
            } catch {
                throw ContractNotApplicable("刚才空着的回环端口 \(port) 被别人占了：\(error)")
            }
            do {
                let transport = try await within(setup.patience, "连到刚开的监听口") {
                    try await fabric.connect(to: endpoint)
                }
                let failure = fabric.lastConnectFailure(to: endpoint)
                await close(transport)
                await close(listener)
                try require(failure == nil, "连上之后还说着上一次没连上的原因：\(describe(failure))")
            } catch {
                await close(listener)
                throw error
            }
        }
    }

    private static func describe(_ failure: TransportConnectFailure?) -> String {
        guard let failure else { return "nil" }
        return "\(failure.reason.rawValue) / \(failure.code.map(String.init) ?? "nil")"
    }

    /// 同步抛：上层（各 Sink）靠这个立刻知道反连端口没开起来，而不是之后空等车机。
    public static func listenOnBusyPortThrows(_ setup: Setup) async throws {
        try await clause(setup) {
            let first = try setup.fabric.listen(on: TransportEndpoint("127.0.0.1:0"))
            let port = await settledPort(of: first)
            guard port > 0 else {
                await close(first)
                throw ContractViolation("第一个监听器一直报不出端口")
            }
            do {
                let second = try setup.fabric.listen(on: TransportEndpoint("127.0.0.1:\(port)"))
                await close(second)
                await close(first)
            } catch {
                await close(first)
                // 上层要靠这个值才敢对用户说「端口被别的应用占用」，所以不能只是「抛了个错」。
                try require(
                    error as? TransportError == .addressInUse,
                    "端口 \(port) 已被占用，第二次 listen 抛的是 \(error)，应为 TransportError.addressInUse")
                return
            }
            throw ContractViolation("端口 \(port) 已被占用，第二次 listen 却没有抛错")
        }
    }

    public static func listenerCloseReleasesThePort(_ setup: Setup) async throws {
        try await clause(setup) {
            let listener = try setup.fabric.listen(on: TransportEndpoint("127.0.0.1:0"))
            let port = await settledPort(of: listener)
            guard port > 0 else {
                await close(listener)
                throw ContractViolation("监听器一直报不出端口")
            }
            await listener.close()
            // 只用「连接」来探，不用裸套接字去绑：BSD 套接字刚释放的端口，Network.framework 立刻去绑会得到
            // EADDRINUSE（实测），那样探针自己就会让后面的重新监听失败。
            if let stillOpen = RawTCPPeer.dial(port: port, timeoutMillis: 500) {
                RawTCPPeer.shut(stillOpen)
                throw ContractViolation("close() 返回之后端口 \(port) 仍然连得上")
            }
            let again: any TransportListener
            do {
                again = try setup.fabric.listen(on: TransportEndpoint("127.0.0.1:\(port)"))
            } catch {
                throw ContractViolation("close() 返回之后立刻重新监听端口 \(port) 失败：\(error)")
            }
            let againPort = await settledPort(of: again)
            let dialed = RawTCPPeer.dial(port: port)
            let accepted = try? await accept(again, seconds: 3)
            if let dialed { RawTCPPeer.shut(dialed) }
            if let accepted { await close(accepted) }
            await close(again)
            try require(againPort == port, "重新监听后 port 读数是 \(againPort)，应为 \(port)")
            try require(dialed != nil && accepted != nil, "重新监听后没有收到随后的入站连接")
        }
    }

    public static func listenerCloseEndsTheConnectionStream(_ setup: Setup) async throws {
        try await clause(setup) {
            let listener = try setup.fabric.listen(on: TransportEndpoint("127.0.0.1:0"))
            _ = await settledPort(of: listener)
            try require(listener.lost == nil, "还开着的监听口说自己没了（\(String(describing: listener.lost))）")
            await listener.close()
            do {
                try await within(setup.patience, "连接流结束") { for await _ in listener.connections {} }
            } catch is ContractTimeout {
                throw ContractViolation("listener.close() 之后 \(setup.patience) 秒连接流仍未结束")
            }
            // 使用方自己关的不算「监听口自己没了」：不然每次正常收场都会被上层当成坏了、去重新监听。
            try require(
                listener.lost == nil, "调用方 close() 关掉的监听口说自己没了（\(String(describing: listener.lost))）")
        }
    }

    /// 已经接进来、但使用方还没从连接流里取走的连接：监听口关闭时由监听口关掉，对端看到连接结束。
    /// 场景：邀请的应答在路上丢了，手机判失败、关掉监听口，而车机已经反连进来。没人会再去取这条连接，
    /// 监听口不管的话，它的描述符和读线程就一直留着，车机那头也干等。
    public static func listenerCloseDropsUntakenConnections(_ setup: Setup) async throws {
        try await clause(setup) {
            let listener = try setup.fabric.listen(on: TransportEndpoint("127.0.0.1:0"))
            let port = await settledPort(of: listener)
            var peers: [Int32] = []
            for _ in 0..<3 {
                guard let peer = RawTCPPeer.dial(port: port) else {
                    peers.forEach(RawTCPPeer.shut)
                    await close(listener)
                    throw ContractViolation("裸套接字连不上被测监听器（端口 \(port)）")
                }
                peers.append(peer)
            }
            // 给适配器时间把它们接进来。还留在系统队列里的那些不算数：关监听套接字时系统自己会复位它们。
            try await Task.sleep(nanoseconds: 400_000_000)
            await listener.close()
            let waiting = peers
            let limit = setup.reclaimLimit
            let ended: [Bool] = await withCheckedContinuation { done in
                Thread.detachNewThread {
                    // 三条共用一个截止时刻，不是每条各等一个时限。
                    let deadline = Date().addingTimeInterval(limit)
                    done.resume(
                        returning: waiting.map {
                            RawTCPPeer.waitForClose($0, seconds: max(0.2, deadline.timeIntervalSinceNow))
                        })
                }
            }
            peers.forEach(RawTCPPeer.shut)
            let open = ended.filter { !$0 }.count
            try require(
                open == 0, "监听口关闭 \(limit) 秒后，3 条没被取走的连接里还有 \(open) 条对端看着是连着的")
        }
    }

    public static func malformedEndpointsAreRejected(_ setup: Setup) async throws {
        try await clause(setup) {
            var problems: [String] = []
            let fabric = setup.fabric
            for bad in ["no-port", "127.0.0.1:", ":8080", "127.0.0.1:99999", "127.0.0.1:abc"] {
                if let listener = try? fabric.listen(on: TransportEndpoint(bad)) {
                    problems.append("listen(\"\(bad)\") 没抛")
                    await close(listener)
                }
                do {
                    let transport = try await within(4, "connect(\"\(bad)\")") {
                        try await fabric.connect(to: TransportEndpoint(bad))
                    }
                    problems.append("connect(\"\(bad)\") 居然成功")
                    await close(transport)
                } catch is ContractTimeout {
                    problems.append("connect(\"\(bad)\") 4 秒不返回")
                } catch {}
            }
            try require(problems.isEmpty, problems.joined(separator: "；"))
        }
    }

    /// 端点写的是 127.0.0.1，就不该从局域网地址连得进来。
    public static func listenBindsOnlyTheGivenAddress(_ setup: Setup) async throws {
        guard let lan = setup.lanAddress else { throw ContractNotApplicable("本机没有非回环的 IPv4 地址") }
        try await clause(setup) {
            let listener = try setup.fabric.listen(on: TransportEndpoint("127.0.0.1:0"))
            let port = await settledPort(of: listener)
            let viaLoopback = RawTCPPeer.dial(port: port)
            let viaLan = RawTCPPeer.dial(host: lan, port: port, timeoutMillis: 1000)
            if let viaLoopback { RawTCPPeer.shut(viaLoopback) }
            if let viaLan { RawTCPPeer.shut(viaLan) }
            await close(listener)
            try require(viaLoopback != nil, "经 127.0.0.1:\(port) 都连不上")
            try require(viaLan == nil, "监听的是 127.0.0.1，经 \(lan):\(port) 也连得上：实际绑了所有网卡")
        }
    }

    public static func ipv6LoopbackWorks(_ setup: Setup) async throws {
        guard RawTCPPeer.hasIPv6Loopback() else { throw ContractNotApplicable("本机没有 IPv6 回环地址") }
        try await clause(setup) {
            let pair: Pair
            do {
                pair = try await makePair(setup, host: "[::1]")
            } catch let error as ContractViolation {
                throw error
            } catch {
                throw ContractViolation("在 [::1] 上监听并连接失败：\(error)")
            }
            do {
                try await pair.client.send(Data("v6".utf8))
                let got = try await read(pair.server, count: 2, setup)
                try require(got == Data("v6".utf8), "经 IPv6 收到的内容不对")
            } catch {
                await tearDown(pair)
                throw error
            }
            await tearDown(pair)
        }
    }

    /// 对端是一个等待队列被塞满的回环端口：系统丢弃连接请求，不应答也不拒绝。
    public static func connectToSilentPeerTimesOut(_ setup: Setup) async throws {
        guard let silent = RawTCPPeer.silentPort() else {
            throw ContractNotApplicable("这个系统上造不出不应答的回环端口（等待队列塞不满）")
        }
        defer { silent.held.forEach(RawTCPPeer.shut) }
        let port = silent.port
        try await clause(setup) {
            let fabric = setup.quickConnectFabric
            do {
                let transport = try await within(setup.quickConnectLimit, "connect 到不应答的端口") {
                    try await fabric.connect(to: TransportEndpoint("127.0.0.1:\(port)"))
                }
                await close(transport)
            } catch let error as ContractTimeout {
                throw ContractViolation("connect 既不成功也不失败：\(error)")
            } catch let error as TransportError {
                try require(error == .timedOut, "抛的是 TransportError.\(error)，应为 timedOut")
                if setup.reportsConnectFailure {
                    let failure = fabric.lastConnectFailure(to: TransportEndpoint("127.0.0.1:\(port)"))
                    try require(
                        failure?.reason == .timedOut, "没连上的原因说的是 \(describe(failure))，应为 timedOut")
                }
                return
            } catch {
                throw ContractViolation("抛的不是 TransportError：\(error)")
            }
            throw ContractViolation("连到不应答的端口居然成功了")
        }
    }

    /// 车机卡住不读是真会发生的事；send 永久挂起会把整条投屏流水线拖死。
    public static func sendToStalledPeerFailsInBoundedTime(_ setup: Setup) async throws {
        try await clause(setup) {
            let listener = try setup.fabric.listen(on: TransportEndpoint("127.0.0.1:0"))
            let port = await settledPort(of: listener)
            guard let peer = RawTCPPeer.dial(port: port) else {
                await close(listener)
                throw ContractViolation("裸套接字连不上被测监听器（端口 \(port)）")
            }
            let server: any Transport
            do {
                server = try await accept(listener, seconds: setup.patience)
            } catch {
                RawTCPPeer.shut(peer)
                await close(listener)
                throw error
            }
            let chunk = Data(repeating: 0x55, count: 256 * 1024)
            let sent = Locked(0)
            let lastProgress = Locked(Date())
            let failure = Locked<(any Error)?>(nil)
            let finished = Locked(false)
            let pump = Task {
                do {
                    while true {
                        try await server.send(chunk)
                        sent.update { $0 += chunk.count }
                        lastProgress.set(Date())
                    }
                } catch {
                    failure.set(error)
                }
                finished.set(true)
            }
            // 写满缓冲要一点时间，所以只看「最近一次有进展」到现在过了多久；超过上限 1 秒还没失败就不等了。
            var stalled = 0.0
            while !finished.value {
                stalled = Date().timeIntervalSince(lastProgress.value)
                if stalled > setup.sendStallLimit + 1 { break }
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            let failed = failure.value
            if finished.value { stalled = Date().timeIntervalSince(lastProgress.value) }
            pump.cancel()
            RawTCPPeer.shut(peer)
            // 这时被测连接可能还卡在 send 里，关闭不等它。
            Task { await close(server) }
            await close(listener)
            let progress = "发出 \(sent.value / 1024) KB 后停滞 \(String(format: "%.1f", stalled)) 秒"
            guard let failed else { throw ContractViolation("\(progress)，send 仍未失败") }
            try require(failed is TransportError, "\(progress)后抛出，但不是 TransportError：\(failed)")
            try require(
                stalled <= setup.sendStallLimit, "\(progress)才失败，超过上限 \(setup.sendStallLimit) 秒")
            // 说得出「是我们自己判死的、卡了多久」的适配器：这时候要说，而且数不能离谱（不到半秒、或者比上限还长
            // 一截都不对）。
            if setup.reportsSendStall {
                guard let millis = server.sendStalledMillis else {
                    throw ContractViolation("\(progress)后判死，但 sendStalledMillis 是 nil")
                }
                try require(
                    millis >= 500 && Double(millis) <= (setup.sendStallLimit + 1) * 1000,
                    "sendStalledMillis = \(millis)，和停滞的 \(String(format: "%.1f", stalled)) 秒对不上")
            }
        }
    }

    /// 本端 close 之后，对端继续发：对端的发送应当很快失败（连接被回收），而不是一直被本端的缓冲吃掉。
    public static func closedConnectionIsReclaimedWhilePeerKeepsSending(_ setup: Setup) async throws {
        try await clause(setup) {
            let listener = try setup.fabric.listen(on: TransportEndpoint("127.0.0.1:0"))
            let port = await settledPort(of: listener)
            guard let peer = RawTCPPeer.dial(port: port) else {
                await close(listener)
                throw ContractViolation("裸套接字连不上被测监听器（端口 \(port)）")
            }
            let server: any Transport
            do {
                server = try await accept(listener, seconds: setup.patience)
            } catch {
                RawTCPPeer.shut(peer)
                await close(listener)
                throw error
            }
            await server.close()
            let limit = setup.reclaimLimit
            let failedAfter: Double? = await withCheckedContinuation { done in
                Thread.detachNewThread {
                    done.resume(returning: RawTCPPeer.sendUntilFailure(peer, seconds: limit))
                }
            }
            RawTCPPeer.shut(peer)
            await close(listener)
            try require(failedAfter != nil, "本端 close 之后 \(limit) 秒，对端的发送一直没有失败：连接没有被回收")
        }
    }

    /// 关闭方自己还有 1 MB 没读：它 close 之前发出的 256 KB 仍要全部送到对端
    /// （带着未读数据关套接字，系统发的是复位，对端缓冲里的数据会被丢掉）。
    public static func unreadInboundDoesNotLoseOutbound(_ setup: Setup) async throws {
        try await clause(setup) {
            try await withPair(setup) { pair in
                try await pair.client.send(randomData(1024 * 1024))
                try await Task.sleep(nanoseconds: 200_000_000)
                let payload = randomData(256 * 1024)
                let client = pair.client
                async let received = readToEnd(client, setup, seconds: 20)
                try await pair.server.send(payload)
                await pair.server.close()
                let delivered = try await received
                try require(delivered == payload, "发出 \(payload.count) 字节，对端只收到 \(delivered.count) 字节")
            }
        }
    }

    public static func resetDuringPendingSendFailsTheSend(_ setup: Setup) async throws {
        try await clause(setup) {
            let listener = try setup.fabric.listen(on: TransportEndpoint("127.0.0.1:0"))
            let port = await settledPort(of: listener)
            guard let peer = RawTCPPeer.dial(port: port) else {
                await close(listener)
                throw ContractViolation("裸套接字连不上被测监听器（端口 \(port)）")
            }
            let server: any Transport
            do {
                server = try await accept(listener, seconds: setup.patience)
            } catch {
                RawTCPPeer.shut(peer)
                await close(listener)
                throw error
            }
            let chunk = Data(repeating: 0x55, count: 256 * 1024)
            let sent = Locked(0)
            let outcome = Locked<String?>(nil)
            let pump = Task {
                do {
                    while true {
                        try await server.send(chunk)
                        sent.update { $0 += chunk.count }
                    }
                } catch {
                    outcome.set("\(error)")
                }
            }
            // 等发送停滞（对端不读，缓冲写满），再让对端带着未读数据直接关：系统发复位。
            var previous = -1
            var steady = 0
            let fillDeadline = Date().addingTimeInterval(5)
            while steady < 3, Date() < fillDeadline, outcome.value == nil {
                try? await Task.sleep(nanoseconds: 100_000_000)
                let now = sent.value
                steady = now == previous ? steady + 1 : 0
                previous = now
            }
            let stalledAt = sent.value
            let failedEarly = outcome.value
            RawTCPPeer.shut(peer)
            let resetAt = Date()
            while outcome.value == nil, Date().timeIntervalSince(resetAt) < setup.patience {
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            let result = outcome.value
            pump.cancel()
            Task { await close(server) }
            await close(listener)
            try require(failedEarly == nil, "对端还没复位，send 就已经失败了：\(failedEarly ?? "")")
            try require(
                result != nil, "停滞时已发 \(stalledAt / 1024) KB；对端复位后 \(setup.patience) 秒，挂起的 send 仍未返回")
        }
    }

    /// 半关：对端只结束自己的发送方向（发 FIN），还在收。两个适配器对它的处理一样——整条连接作废：
    /// 入站流结束（上层靠这个知道断了），之后的 send 抛 `closed`。
    public static func peerHalfCloseEndsTheConnection(_ setup: Setup) async throws {
        try await clause(setup) {
            try await withRawPeer(setup) { server, peer in
                RawTCPPeer.finishSending(peer)
                let rest = try await readToEnd(server, setup)
                try require(rest.isEmpty, "对端什么都没发，本端却读到 \(rest.count) 字节")
                try await requireSendFailsWithClosed(server, "对端半关之后", setup)
            }
        }
    }

    /// 没有数据在途时对端直接复位（车机断电重启后收到我们的包，回的就是这个）。
    public static func idleResetEndsTheConnection(_ setup: Setup) async throws {
        try await clause(setup) {
            try await withRawPeer(setup, closingPeer: false) { server, peer in
                RawTCPPeer.reset(peer)
                _ = try await readToEnd(server, setup)
                try await requireSendFailsWithClosed(server, "对端复位之后", setup)
            }
        }
    }

    /// 一边在发、一边在收的时候两端几乎同时 close，重复 30 轮，每轮的关闭时机错开一点。
    /// 每一轮都要收场：发送方以成功或 `TransportError` 结束，两边的入站流都结束，没有谁挂住。
    /// 这条同时是给线程检查器（TSan）跑的：关闭与读写并发，是适配器里最容易出数据竞争的地方。
    public static func closeRacingWithTrafficSettles(_ setup: Setup) async throws {
        try await clause(setup, limit: 120) {
            var listener = try setup.fabric.listen(on: TransportEndpoint("127.0.0.1:0"))
            var port = await settledPort(of: listener)
            var replaced = 0
            var failure: (any Error)?
            for round in 0..<30 where failure == nil {
                do {
                    // 连接报「本地地址已被占用」时换一个监听口接着来（见 connectToOwnListener 的说明）。
                    let client = try await connectToOwnListener(
                        setup, listener: &listener, port: &port, replaced: &replaced,
                        what: "第 \(round) 轮的 connect")
                    let server = try await accept(listener, seconds: setup.patience)
                    let sender = Task { () -> String? in
                        let chunk = Data(repeating: 0x33, count: 16 * 1024)
                        do {
                            while true { try await client.send(chunk) }
                        } catch is TransportError {
                            return nil
                        } catch {
                            return "send 抛的不是 TransportError：\(error)"
                        }
                    }
                    let serverReader = Task { for await _ in server.incoming {} }
                    let clientReader = Task { for await _ in client.incoming {} }
                    try await Task.sleep(nanoseconds: UInt64(round % 6) * 1_000_000)
                    async let closingClient: Void = client.close()
                    async let closingServer: Void = server.close()
                    _ = await (closingClient, closingServer)
                    let problem = try await within(setup.patience, "第 \(round) 轮收场") { () -> String? in
                        let problem = await sender.value
                        await serverReader.value
                        await clientReader.value
                        return problem
                    }
                    try require(problem == nil, "第 \(round) 轮：\(problem ?? "")")
                } catch {
                    failure = error
                }
            }
            await close(listener)
            if let timeout = failure as? ContractTimeout { throw ContractViolation("\(timeout)") }
            if let failure { throw failure }
        }
    }

    /// 资源释放。重连是投屏的常态（车机熄火再点火、热点闪断），每次漏一个描述符或线程，跑上一天就开不了新连接了。
    ///
    /// 同样的活干两遍，比较第一遍结束与第二遍结束时的描述符数和线程数。每一遍：整套「监听、连接、关闭」5 轮
    /// （监听口也在反复开关），再在一个监听口上建 `churnConnections / 2` 条连接，每条发一个字节就两头关掉。
    /// 拿第一遍结束时当基准，而不是拿开始时：线程池、事件队列这些会在头一遍里涨到位，那不是泄漏；
    /// 泄漏是随连接数涨的，第二遍会原样再涨一次。
    public static func churnDoesNotLeak(_ setup: Setup) async throws {
        try await clause(setup, limit: 300) {
            let connections = max(1, setup.churnConnections / 2)
            let pass: @Sendable () async throws -> Void = {
                for _ in 0..<5 {
                    try await withPair(setup) { pair in
                        let payload = Data(repeating: 0x5A, count: 1024)
                        try await pair.client.send(payload)
                        _ = try await read(pair.server, count: payload.count, setup)
                        try await pair.server.send(payload)
                        _ = try await read(pair.client, count: payload.count, setup)
                    }
                }
                let fabric = setup.fabric
                var listener = try fabric.listen(on: TransportEndpoint("127.0.0.1:0"))
                var port = await settledPort(of: listener)
                var replaced = 0
                do {
                    for index in 0..<connections {
                        let client: any Transport
                        do {
                            // 「本地地址已被占用」：这个监听口的端口号撞上了系统里还没清掉的旧连接，换一个监听口
                            // 接着来（见 connectToOwnListener 的说明）；别的错误照旧算违约。
                            client = try await connectToOwnListener(
                                setup, listener: &listener, port: &port, replaced: &replaced,
                                what: "第 \(index) 条连接的 connect")
                        } catch let error as TransportError {
                            throw ContractViolation(
                                "连着建连、关闭，第 \(index) 条连接的 connect 抛 \(error)；\(descriptorNote())")
                        }
                        let server = try await accept(listener, seconds: setup.patience)
                        try await client.send(Data([UInt8(truncatingIfNeeded: index)]))
                        _ = try await read(server, count: 1, setup)
                        await client.close()
                        await server.close()
                    }
                } catch {
                    await close(listener)
                    if let timeout = error as? ContractTimeout { throw ContractViolation("\(timeout)") }
                    throw error
                }
                await close(listener)
            }

            try await pass()
            // 关闭是异步收尾的（等对端的结束、取消回调、线程退出）：等读数不再变。
            let first = await settledResources(descriptorsAtMost: Int.max, threadsAtMost: Int.max, setup)
            try await pass()
            // 余量：描述符 2 个、线程 8 个，留给运行时自己的动静；真漏的话是成百上千。
            let second = await settledResources(
                descriptorsAtMost: first.descriptors + 2,
                threadsAtMost: first.threads.map { $0 + 8 } ?? Int.max,
                setup)
            let each = 5 + connections
            try require(
                second.descriptors <= first.descriptors + 2,
                "同样的 \(each) 次建连关闭再做一遍，打开的描述符从 \(first.descriptors) 个变成 \(second.descriptors) 个，等了 \(setup.reclaimLimit) 秒也没有回落"
            )
            if let before = first.threads, let after = second.threads {
                try require(
                    after <= before + 8,
                    "同样的 \(each) 次建连关闭再做一遍，线程从 \(before) 个变成 \(after) 个，等了 \(setup.reclaimLimit) 秒也没有回落")
            }
        }
    }

    /// 进程的描述符用光（EMFILE）时：`connect` 与 `listen` 抛错，不挂住、不崩；描述符腾出来之后一切照旧。
    /// 这条会临时压低本进程的描述符上限，只能和别的用例串行跑。
    ///
    /// 「用光」这个状态自己会漏：别处（包括被测适配器此前关掉的连接）晚一步关描述符，就腾出了空位。
    /// 所以调用成功不算违约——能开出套接字只说明当时有空位——把空位补上再试，直到看见它在真的用光时抛错。
    /// 违约只有两种：挂住不返回；腾出来之后恢复不了。
    public static func descriptorExhaustionIsSurvivable(_ setup: Setup) async throws {
        try await clause(setup, limit: 120) {
            let fabric = setup.fabric
            // 先正常连一次：适配器头一次用到的线程、队列在描述符用光之前建好。
            let (listener, port, warm) = try await listenAndConnect(setup)
            let warmServer = try await accept(listener, seconds: setup.patience)
            await close(warm)
            await close(warmServer)
            // 等刚关掉的连接把描述符还回去，少一些中途腾出空位的机会。
            _ = await settledResources(descriptorsAtMost: Int.max, threadsAtMost: Int.max, setup)

            guard var held = RawTCPPeer.exhaustDescriptors() else {
                await close(listener)
                throw ContractNotApplicable("没能把本进程的描述符占满")
            }
            var problems: [String] = []
            var connectThrew = false
            var listenThrew = false
            var strays = 0
            for _ in 0..<40 where !(connectThrew && listenThrew) && problems.isEmpty {
                RawTCPPeer.topUp(&held)
                if !connectThrew {
                    do {
                        let transport = try await within(setup.patience, "描述符用光时的 connect") {
                            try await fabric.connect(to: TransportEndpoint("127.0.0.1:\(port)"))
                        }
                        // 连上了：当时有空位。关掉它（监听口那一头稍后一并收掉），补上空位再试。
                        strays += 1
                        await close(transport)
                    } catch is ContractTimeout {
                        problems.append("描述符用光时 connect \(setup.patience) 秒不返回")
                    } catch {
                        connectThrew = true
                    }
                }
                RawTCPPeer.topUp(&held)
                if !listenThrew {
                    do {
                        let second = try fabric.listen(on: TransportEndpoint("127.0.0.1:0"))
                        await close(second)
                    } catch {
                        listenThrew = true
                    }
                }
                if !(connectThrew && listenThrew) { try? await Task.sleep(nanoseconds: 50_000_000) }
            }
            RawTCPPeer.release(held)

            // 中途连上的那几条，监听口这一头也收掉，免得下面把它们当成新连接。
            for _ in 0..<strays {
                if let stale = try? await accept(listener, seconds: 1) { await close(stale) }
            }
            guard problems.isEmpty, connectThrew, listenThrew else {
                await close(listener)
                if !problems.isEmpty { throw ContractViolation(problems.joined(separator: "；")) }
                throw ContractNotApplicable("描述符用光的状态保持不住：试了 40 次，每次都有别处腾出空位")
            }

            do {
                let client = try await within(setup.patience, "描述符腾出来之后的 connect") {
                    try await fabric.connect(to: TransportEndpoint("127.0.0.1:\(port)"))
                }
                let server = try await accept(listener, seconds: setup.patience)
                try await client.send(Data("still alive".utf8))
                let got = try await read(server, count: 11, setup)
                if got != Data("still alive".utf8) { problems.append("描述符腾出来之后数据不对") }
                await close(client)
                await close(server)
            } catch {
                problems.append("描述符腾出来之后原来的监听口连不上了：\(error)")
            }
            await close(listener)
            try require(problems.isEmpty, problems.joined(separator: "；"))
        }
    }

    // MARK: 取消

    /// 用户点了「停止」，上层取消正在跑的任务。这时如果一个 connect 正等着对端应答，它得马上放手：
    /// 等它自己的超时（默认十秒）才返回的话，收尾被它拖着，端口也一直占着，用户马上再投就会撞上。
    public static func cancelledConnectReturnsPromptly(_ setup: Setup) async throws {
        guard let fabric = setup.patientFabric else {
            throw ContractNotApplicable("没有提供时限很长的同类 fabric（Setup.patientFabric）")
        }
        guard let silent = RawTCPPeer.silentPort() else {
            throw ContractNotApplicable("这个系统上造不出不应答的回环端口（等待队列塞不满）")
        }
        defer { silent.held.forEach(RawTCPPeer.shut) }
        let port = silent.port
        try await clause(setup) {
            // 第 0 轮是热身：网络栈头一次用会开几个常驻的描述符，那不是泄漏。基准在热身之后取。
            var baseline = Resources(descriptors: 0, threads: nil)
            for round in 0..<6 {
                if round == 1 {
                    baseline = await settledResources(
                        descriptorsAtMost: Int.max, threadsAtMost: Int.max, setup)
                }
                let outcome = Locked<Result<Void, any Error>?>(nil)
                let connecting = Task {
                    do {
                        let transport = try await fabric.connect(to: TransportEndpoint("127.0.0.1:\(port)"))
                        await close(transport)
                        outcome.set(.success(()))
                    } catch {
                        outcome.set(.failure(error))
                    }
                }
                // 让它确实进到「等对端应答」里；每一轮等的时间不一样，取消落在不同的时刻。
                try await Task.sleep(nanoseconds: UInt64(50 + round * 60) * 1_000_000)
                try require(
                    outcome.value == nil,
                    "第 \(round) 轮：还没取消，connect 就已经返回了（\(String(describing: outcome.value))）")
                let cancelledAt = Date()
                connecting.cancel()
                while outcome.value == nil, Date().timeIntervalSince(cancelledAt) < setup.cancelLimit + 2 {
                    try? await Task.sleep(nanoseconds: 5_000_000)
                }
                let took = Date().timeIntervalSince(cancelledAt)
                guard let result = outcome.value else {
                    throw ContractViolation(
                        "第 \(round) 轮：取消之后 \(String(format: "%.1f", took)) 秒 connect 仍未返回（上限 \(setup.cancelLimit) 秒）"
                    )
                }
                try require(
                    took <= setup.cancelLimit,
                    "第 \(round) 轮：取消之后 \(String(format: "%.2f", took)) 秒 connect 才返回，上限 \(setup.cancelLimit) 秒"
                )
                if case .success = result { throw ContractViolation("第 \(round) 轮：连到不应答的端口居然成功了") }
            }
            // 调用方自己不等了，不算「没连上」：之后记「没连上」的地方不该拿到它。
            try require(
                fabric.lastConnectFailure(to: TransportEndpoint("127.0.0.1:\(port)")) == nil,
                "调用方取消的 connect 也被记成了没连上")
            // 被取消的连接不留描述符。
            let after = await settledResources(
                descriptorsAtMost: baseline.descriptors, threadsAtMost: Int.max, setup)
            try require(
                after.descriptors <= baseline.descriptors,
                "取消了 5 次 connect 之后描述符从 \(baseline.descriptors) 个变成 \(after.descriptors) 个")
        }
    }

    /// 对端不读、send 卡着的时候任务被取消：send 得马上返回。这条消息可能只写出去一半，
    /// 所以连接就此作废——之后的 send 抛错，入站流结束，对端看到连接断开。
    public static func cancelledStalledSendReturnsPromptly(_ setup: Setup) async throws {
        guard let fabric = setup.patientFabric else {
            throw ContractNotApplicable("没有提供时限很长的同类 fabric（Setup.patientFabric）")
        }
        try await clause(setup) {
            let listener = try fabric.listen(on: TransportEndpoint("127.0.0.1:0"))
            let port = await settledPort(of: listener)
            guard let peer = RawTCPPeer.dial(port: port) else {
                await close(listener)
                throw ContractViolation("裸套接字连不上被测监听器（端口 \(port)）")
            }
            defer { RawTCPPeer.shut(peer) }
            let server: any Transport
            do {
                server = try await accept(listener, seconds: setup.patience)
            } catch {
                await close(listener)
                throw error
            }
            let stalled = try await stallASend(on: server, setup)
            let cancelledAt = Date()
            stalled.pump.cancel()
            while !stalled.finished.value, Date().timeIntervalSince(cancelledAt) < setup.cancelLimit + 2 {
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
            let took = Date().timeIntervalSince(cancelledAt)
            let returned = stalled.finished.value
            let failure = stalled.failure.value
            var problems: [String] = []
            if !returned {
                problems.append("取消之后 \(String(format: "%.1f", took)) 秒 send 仍未返回（上限 \(setup.cancelLimit) 秒）")
            } else if took > setup.cancelLimit {
                problems.append("取消之后 \(String(format: "%.2f", took)) 秒 send 才返回，上限 \(setup.cancelLimit) 秒")
            } else if failure == nil {
                problems.append("被取消的 send 没有抛错")
            }
            if returned {
                // 连接作废：再发抛错（不挂住），入站流结束，对端看到断开。
                do {
                    try await within(setup.patience, "取消之后的 send") { try await server.send(Data([1])) }
                    problems.append("取消之后连接还能 send：一条消息可能只发了一半，后面的数据接上去就是错的")
                } catch let error as ContractTimeout {
                    problems.append("取消之后的 send 既不成功也不抛错：\(error)")
                } catch {
                }
                let ended =
                    (try? await within(setup.patience, "入站流结束") {
                        for await _ in server.incoming {}
                        return true
                    }) ?? false
                if !ended { problems.append("取消之后入站流没有结束") }
                if !RawTCPPeer.waitForClose(peer, seconds: setup.patience) {
                    problems.append("取消之后对端一直没有看到连接断开")
                }
            }
            await close(server)
            await close(listener)
            try require(problems.isEmpty, problems.joined(separator: "；"))
        }
    }

    /// 用户看到的那个场景：点停止，马上再点投屏。上层的做法是取消任务、关连接、关监听口，然后在同一个
    /// 端口上重新监听。前一条连接的 send 还卡着也不能挡住这一切。
    public static func stopThenRestartOnTheSamePort(_ setup: Setup) async throws {
        guard let fabric = setup.patientFabric else {
            throw ContractNotApplicable("没有提供时限很长的同类 fabric（Setup.patientFabric）")
        }
        try await clause(setup) {
            let listener = try fabric.listen(on: TransportEndpoint("127.0.0.1:0"))
            let port = await settledPort(of: listener)
            guard let peer = RawTCPPeer.dial(port: port) else {
                await close(listener)
                throw ContractViolation("裸套接字连不上被测监听器（端口 \(port)）")
            }
            defer { RawTCPPeer.shut(peer) }
            let server: any Transport
            do {
                server = try await accept(listener, seconds: setup.patience)
            } catch {
                await close(listener)
                throw error
            }
            let stalled = try await stallASend(on: server, setup)

            // 停止：取消、关连接、关监听口，一口气做完，像上层收尾那样等它们都返回。
            let stopAt = Date()
            stalled.pump.cancel()
            do {
                try await within(setup.cancelLimit + 2, "收尾（取消、关连接、关监听口）") {
                    await stalled.pump.value
                    await server.close()
                    await listener.close()
                }
            } catch {
                await close(listener)
                throw ContractViolation("停止之后收尾没有按时完成：\(error)")
            }
            let teardown = Date().timeIntervalSince(stopAt)
            try require(
                teardown <= setup.cancelLimit,
                "停止之后收尾用了 \(String(format: "%.2f", teardown)) 秒，上限 \(setup.cancelLimit) 秒")

            // 马上再来：同一个端口。
            let again: any TransportListener
            do {
                again = try fabric.listen(on: TransportEndpoint("127.0.0.1:\(port)"))
            } catch {
                throw ContractViolation("收尾之后立刻在端口 \(port) 上重新监听失败：\(error)")
            }
            do {
                let client = try await within(setup.patience, "连到重新监听的端口") {
                    try await fabric.connect(to: TransportEndpoint("127.0.0.1:\(port)"))
                }
                let accepted = try await accept(again, seconds: setup.patience)
                try await within(setup.patience, "在新连接上发数据") { try await client.send(Data([7])) }
                let got = try await read(accepted, count: 1, setup)
                await close(client)
                await close(accepted)
                await close(again)
                try require(got == Data([7]), "重新监听后收到的数据不对")
            } catch {
                await close(again)
                if let timeout = error as? ContractTimeout { throw ContractViolation("\(timeout)") }
                throw error
            }
        }
    }

    /// 不取消、只关连接：另一个任务里卡着的 send 也得马上放手。收尾的代码常常是「关掉连接，再等发送的任务结束」，
    /// 卡着的 send 要是等到自己的停滞时限才失败，收尾就被它拖住。
    public static func closeFailsAStalledSendPromptly(_ setup: Setup) async throws {
        guard let fabric = setup.patientFabric else {
            throw ContractNotApplicable("没有提供时限很长的同类 fabric（Setup.patientFabric）")
        }
        try await clause(setup) {
            let listener = try fabric.listen(on: TransportEndpoint("127.0.0.1:0"))
            let port = await settledPort(of: listener)
            guard let peer = RawTCPPeer.dial(port: port) else {
                await close(listener)
                throw ContractViolation("裸套接字连不上被测监听器（端口 \(port)）")
            }
            defer { RawTCPPeer.shut(peer) }
            let server: any Transport
            do {
                server = try await accept(listener, seconds: setup.patience)
            } catch {
                await close(listener)
                throw error
            }
            let stalled = try await stallASend(on: server, setup)
            let closedAt = Date()
            var problems: [String] = []
            do {
                try await within(setup.cancelLimit, "close()") { await server.close() }
            } catch {
                problems.append("close() 自己 \(setup.cancelLimit) 秒内没有返回")
            }
            while !stalled.finished.value, Date().timeIntervalSince(closedAt) < setup.cancelLimit + 2 {
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
            let took = Date().timeIntervalSince(closedAt)
            if !stalled.finished.value {
                problems.append(
                    "close() 之后 \(String(format: "%.1f", took)) 秒，卡着的 send 仍未返回（上限 \(setup.cancelLimit) 秒）")
                stalled.pump.cancel()
            } else if took > setup.cancelLimit {
                problems.append(
                    "close() 之后 \(String(format: "%.2f", took)) 秒，卡着的 send 才返回，上限 \(setup.cancelLimit) 秒")
            } else if stalled.failure.value == nil {
                problems.append("连接已经关了，卡着的 send 却没有抛错")
            }
            if !RawTCPPeer.waitForClose(peer, seconds: setup.patience) {
                problems.append("close() 之后对端一直没有看到连接断开")
            }
            await close(listener)
            try require(problems.isEmpty, problems.joined(separator: "；"))
        }
    }

    private struct StalledSend: Sendable {
        let pump: Task<Void, Never>
        let finished: Locked<Bool>
        let failure: Locked<(any Error)?>
    }

    /// 连接两端都报得出对端的 IP 地址，写法固定（点分十进制 / 不带作用域的 IPv6），不带端口。
    ///
    /// 上层靠它把关：亿连是「手机发邀请、车机反连进来」，监听口开着的那段时间同一网络里谁都能连，
    /// 只有知道来源地址才能只认被邀请的那一台。所以入站连接报的必须是**对端**的来源地址，不是本端的。
    public static func connectionsReportThePeerAddress(_ setup: Setup) async throws {
        try await clause(setup) {
            // 一、回环上的一对：两端报的都是 127.0.0.1。
            try await withPair(setup) { pair in
                try requirePeer(pair.server, "127.0.0.1", "接进来的连接（对端从 127.0.0.1 来）")
                try requirePeer(pair.client, "127.0.0.1", "连出去的连接（连的是 127.0.0.1）")
                // 关闭之后还读得到。
                await close(pair.server)
                try requirePeer(pair.server, "127.0.0.1", "接进来的连接关闭之后")
            }
            // 二、监听在所有网卡上（上层就是这样监听的），对端的来源地址和它连的地址不是同一个：
            // 报的得是来源地址。用裸套接字把本端绑在一个地址上、去连另一个地址。
            if let lan = setup.lanAddress {
                var checked = 0
                for (source, target) in [("127.0.0.1", lan), (lan, "127.0.0.1")] {
                    let listener = try setup.fabric.listen(on: TransportEndpoint("0.0.0.0:0"))
                    let port = await settledPort(of: listener)
                    // 这种走法（比如源是回环、目的是局域网地址）系统不一定放行，连不上就跳过这一种。
                    guard
                        let peer = RawTCPPeer.dial(
                            host: target, port: port, timeoutMillis: 1000, from: source)
                    else {
                        await close(listener)
                        continue
                    }
                    do {
                        let server = try await accept(listener, seconds: setup.patience)
                        let reported = server.peerAddress
                        await close(server)
                        RawTCPPeer.shut(peer)
                        await close(listener)
                        try require(
                            reported == source,
                            "对端从 \(source) 连到 \(target)，接进来的连接报的对端地址是 \(reported ?? "nil")，应为 \(source)")
                        checked += 1
                    } catch {
                        RawTCPPeer.shut(peer)
                        await close(listener)
                        throw error
                    }
                }
                try require(checked > 0, "两种「来源地址与目的地址不同」的连法都连不上，验不了报的是不是对端")
                // 三、连出去的一端报的是连到的地址。
                let pair = try await makePair(setup, host: lan)
                let reported = pair.client.peerAddress
                await tearDown(pair)
                try require(reported == lan, "连到 \(lan) 的连接报的对端地址是 \(reported ?? "nil")")
            }
            // 四、IPv6：写法是不带作用域的标准形式。
            if RawTCPPeer.hasIPv6Loopback() {
                let pair = try await makePair(setup, host: "[::1]")
                let (atServer, atClient) = (pair.server.peerAddress, pair.client.peerAddress)
                await tearDown(pair)
                try require(atServer == "::1", "经 [::1] 接进来的连接报的对端地址是 \(atServer ?? "nil")，应为 ::1")
                try require(atClient == "::1", "连到 [::1] 的连接报的对端地址是 \(atClient ?? "nil")，应为 ::1")
            }
        }
    }

    /// 接进来的连接报得出自己是第几条建起来的（`Transport.establishedOrder`），先接进来的号小——两条在
    /// **不同的监听口**上也一样。
    ///
    /// 上层靠它认「这一条比那一条早到」：亿连握手把比业务口第二条还早连在控制口上的连接作废（车机严格
    /// 分阶段反连，那样的不可能是这一次的）。从监听口的流里取出来的先后答不了这个——没取的那几条排在各自
    /// 的流里，隔着流比不出来。编号要是倒着排，被作废的就是这一次真正的控制口，每一次握手都过不去；
    /// 报不出来，那一步就不起作用。所以两样都算违约。
    ///
    /// 摆的是差得开的先后：第一条接进来、取走了，才去连第二条。两条几乎同时到不同的监听口时谁的号小，
    /// 这里不要求（各口各有各的接收线程，系统先叫醒哪个不一定）。
    public static func acceptedConnectionsAreNumberedInOrder(_ setup: Setup) async throws {
        try await clause(setup) {
            let earlier = try setup.fabric.listen(on: TransportEndpoint("127.0.0.1:0"))
            let later = try setup.fabric.listen(on: TransportEndpoint("127.0.0.1:0"))
            var peers: [Int32] = []
            var accepted: [any Transport] = []
            do {
                for listener in [earlier, later] {
                    let port = await settledPort(of: listener)
                    guard let peer = RawTCPPeer.dial(port: port) else {
                        throw ContractViolation("裸套接字连不上被测监听器（端口 \(port)）")
                    }
                    peers.append(peer)
                    // 取到手了才去连下一条：这一条确实已经接进来、编了号。
                    accepted.append(try await accept(listener, seconds: setup.patience))
                }
            } catch {
                peers.forEach(RawTCPPeer.shut)
                for transport in accepted { await close(transport) }
                await close(earlier)
                await close(later)
                throw error
            }
            let orders = accepted.map(\.establishedOrder)
            peers.forEach(RawTCPPeer.shut)
            for transport in accepted { await close(transport) }
            await close(earlier)
            await close(later)
            guard let first = orders[0], let second = orders[1] else {
                throw ContractViolation(
                    "接进来的连接报不出自己是第几条建起来的（先接的 \(orders[0].map(String.init) ?? "nil")、"
                        + "后接的 \(orders[1].map(String.init) ?? "nil")）")
            }
            try require(
                first < second, "先接进来的那条编的是 \(first)，后接进来的（另一个监听口上）是 \(second)：先到的号得小")
        }
    }

    private static func requirePeer(_ transport: any Transport, _ expected: String, _ what: String) throws {
        let reported = transport.peerAddress
        try require(reported == expected, "\(what)报的对端地址是 \(reported ?? "nil")，应为 \(expected)")
    }

    /// 在 `transport` 上不停地发，直到对端不读把它卡住（连续 0.4 秒没有一次 send 返回）。
    /// 返回时那个任务正卡在 send 里。还没卡住它就自己结束了，算违约。
    private static func stallASend(on transport: any Transport, _ setup: Setup) async throws -> StalledSend {
        let chunk = Data(repeating: 0x66, count: 256 * 1024)
        let lastProgress = Locked(Date())
        let finished = Locked(false)
        let failure = Locked<(any Error)?>(nil)
        let pump = Task {
            do {
                while true {
                    try await transport.send(chunk)
                    lastProgress.set(Date())
                }
            } catch {
                failure.set(error)
            }
            finished.set(true)
        }
        let deadline = Date().addingTimeInterval(setup.patience)
        while Date().timeIntervalSince(lastProgress.value) < 0.4 {
            if finished.value {
                throw ContractViolation("对端不读时 send 还没等到取消就自己结束了：\(String(describing: failure.value))")
            }
            if Date() >= deadline {
                pump.cancel()
                throw ContractViolation("对端不读，send 却一直在返回：\(setup.patience) 秒里没有卡住过")
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        if finished.value {
            throw ContractViolation("对端不读时 send 还没等到取消就自己结束了：\(String(describing: failure.value))")
        }
        return StalledSend(pump: pump, finished: finished, failure: failure)
    }

    // MARK: 支撑

    private struct Resources: Equatable {
        var descriptors: Int
        var threads: Int?
    }

    /// 排查用的一句话：本进程此刻开着多少个描述符、上限是多少。连接「关闭」之后描述符是不是当场还回去，
    /// 各适配器不一样；连着建连时撞到上限，报出来的往往只是一个笼统的 refused，带上这句才看得出来。
    static func descriptorNote() -> String {
        let limit = RawTCPPeer.descriptorSoftLimit().map { "\($0)" } ?? "读不出"
        return "此刻本进程开着 \(RawTCPPeer.openDescriptorCount()) 个描述符，上限 \(limit)"
    }

    /// 等描述符数与线程数回落到给定的数以下（最多等 `reclaimLimit` 秒），返回最后读到的数。
    /// 两个上限都给 `Int.max` 时只是等读数稳定：连续三次相同。
    private static func settledResources(
        descriptorsAtMost: Int, threadsAtMost: Int, _ setup: Setup
    ) async -> Resources {
        func sample() -> Resources {
            Resources(descriptors: RawTCPPeer.openDescriptorCount(), threads: RawTCPPeer.threadCount())
        }
        let waitingForStability = descriptorsAtMost == Int.max && threadsAtMost == Int.max
        let deadline = Date().addingTimeInterval(setup.reclaimLimit)
        var last = sample()
        var steady = 0
        while Date() < deadline {
            if !waitingForStability, last.descriptors <= descriptorsAtMost,
                (last.threads ?? 0) <= threadsAtMost
            {
                return last
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
            let now = sample()
            steady = now == last ? steady + 1 : 0
            last = now
            if waitingForStability, steady >= 3 { return last }
        }
        return last
    }

    /// 起监听，让裸套接字连进来，把接受到的连接和裸套接字交给 `body`；收尾时都关掉。
    /// `body` 自己已经把裸套接字关了的，传 `closingPeer: false`。
    private static func withRawPeer(
        _ setup: Setup, closingPeer: Bool = true, _ body: (any Transport, Int32) async throws -> Void
    ) async throws {
        let listener = try setup.fabric.listen(on: TransportEndpoint("127.0.0.1:0"))
        let port = await settledPort(of: listener)
        guard let peer = RawTCPPeer.dial(port: port) else {
            await close(listener)
            throw ContractViolation("裸套接字连不上被测监听器（端口 \(port)）")
        }
        let server: any Transport
        do {
            server = try await accept(listener, seconds: setup.patience)
        } catch {
            RawTCPPeer.shut(peer)
            await close(listener)
            throw error
        }
        do {
            try await body(server, peer)
        } catch {
            if closingPeer { RawTCPPeer.shut(peer) }
            await close(server)
            await close(listener)
            throw error
        }
        if closingPeer { RawTCPPeer.shut(peer) }
        await close(server)
        await close(listener)
    }

    /// 连接已经作废之后的 send：必须抛 `TransportError.closed`，不能成功，也不能挂住。
    private static func requireSendFailsWithClosed(
        _ transport: any Transport, _ when: String, _ setup: Setup
    ) async throws {
        do {
            try await within(setup.patience, "\(when)的 send") { try await transport.send(Data([1])) }
        } catch let error as TransportError {
            try require(error == .closed, "\(when)的 send 抛的是 TransportError.\(error)，应为 closed")
            return
        } catch let error as ContractTimeout {
            throw ContractViolation("\(when)的 send 既不成功也不抛错：\(error)")
        } catch {
            throw ContractViolation("\(when)的 send 抛的不是 TransportError：\(error)")
        }
        throw ContractViolation("\(when)的 send 没有抛错")
    }

    private struct Pair: Sendable {
        let client: any Transport
        let server: any Transport
        let listener: any TransportListener
    }

    /// 整条条款的总时限：哪一步挂住了，也在这里收住。
    private static func clause(
        _ setup: Setup, limit: Double = 60, _ body: @escaping @Sendable () async throws -> Void
    ) async throws {
        do {
            try await within(limit, "整条条款") { try await body() }
        } catch let error as ContractTimeout {
            throw ContractViolation("条款没跑完：\(error)")
        } catch let error as TransportError {
            // 条款没料到的传输错误：原样抛出去（类型不变），先把现场记一句，否则只看得到「refused」。
            FileHandle.standardError.write(
                Data("传输契约：条款里抛出了没料到的 \(error)；\(descriptorNote())\n".utf8))
            throw error
        }
    }

    /// 监听端口：立即可用就立即返回，否则最多等 3 秒。「port 立刻可用」另有条款专门验，
    /// 别的条款用这个宽容的读法，免得一处偏差把后面的条款全盖住。
    private static func settledPort(of listener: any TransportListener) async -> UInt16 {
        let deadline = Date().addingTimeInterval(3)
        while listener.port == 0, Date() < deadline { try? await Task.sleep(nanoseconds: 1_000_000) }
        return listener.port
    }

    private static func close(_ listener: any TransportListener) async {
        _ = try? await within(5, "listener.close()") { await listener.close() }
    }

    private static func close(_ transport: any Transport) async {
        _ = try? await within(5, "transport.close()") { await transport.close() }
    }

    private static func accept(_ listener: any TransportListener, seconds: Double) async throws
        -> any Transport
    {
        do {
            return try await within(seconds, "等待入站连接") {
                for await connection in listener.connections { return connection }
                throw ContractViolation("连接流在给出连接之前就结束了")
            }
        } catch let error as ContractTimeout {
            throw ContractViolation("\(error)")
        }
    }

    private static func makePair(_ setup: Setup, host: String = "127.0.0.1") async throws -> Pair {
        let (listener, _, client) = try await listenAndConnect(setup, host: host)
        do {
            let server = try await accept(listener, seconds: setup.patience)
            return Pair(client: client, server: server, listener: listener)
        } catch {
            await close(client)
            await close(listener)
            throw error
        }
    }

    /// 连自己开着的监听口时最多容忍几次「本地地址已被占用」（每次换一个监听口重来）。
    public static let addressInUseRetries = 8

    /// 撞上「本地地址已被占用」之后换的监听口从这一段里挑，不再让系统分。
    ///
    /// 系统分给监听口的端口和连接本端用的临时端口出自同一段（macOS 49152–65535，Linux 默认 32768–60999）。
    /// 实测撞上是成片的：接着让系统分，分到的是紧挨着的下一个号，往往还撞，连着换几个都连不上。
    /// 这一段在那之外，挑出来的号不会等于哪条连接本端用过的端口。
    public static let replacementPorts: ClosedRange<UInt16> = 20000...29999

    /// 在 `replacementPorts` 里最多试几个号（被别人占着的跳过）。
    static let replacementProbes = 64

    /// 撞上第 `attempt` 次之后等多久再换：0.05 秒起、翻倍、0.5 秒封顶。
    static func addressInUsePause(afterAttempt attempt: Int) -> Double {
        min(0.5, 0.05 * Double(1 << max(0, min(attempt, 8) - 1)))
    }

    /// `replacementPorts` 里顺着往下发的游标，整个进程共用；起点随机，两个测试进程同时跑时少撞到一起。
    private final class ReplacementPorts: @unchecked Sendable {
        private let lock = NSLock()
        private var next = UInt16.random(in: TransportContract.replacementPorts)

        func take() -> UInt16 {
            lock.withLock {
                let port = next
                let range = TransportContract.replacementPorts
                next = port == range.upperBound ? range.lowerBound : port + 1
                return port
            }
        }
    }

    private static let replacements = ReplacementPorts()

    /// 在 `replacementPorts` 里开一个监听口。号被别人占着（listen 抛 `addressInUse`）就试下一个。
    private static func listenOnAReplacementPort(_ fabric: any TransportFabric, host: String) throws
        -> any TransportListener
    {
        for _ in 0..<replacementProbes {
            do {
                return try fabric.listen(on: TransportEndpoint("\(host):\(replacements.take())"))
            } catch let error as TransportError where error == .addressInUse {
                continue
            }
        }
        throw ContractViolation("换监听口：\(replacementPorts) 里连着 \(replacementProbes) 个号都开不了监听")
    }

    /// 连自己开着的监听口（`listener`，端口 `port`）。
    ///
    /// 连接报 `addressInUse` 时把监听口换成 `replacementPorts` 里的一个再连，最多 `addressInUseRetries` 次
    /// （`replaced` 记着这个条款里一共换过几回），每次往标准错误记一句。换下来的监听口由这里关掉，
    /// `listener` 和 `port` 换成新的。
    /// 这不是被测适配器的错：Network.framework 上实测到过，系统刚分给监听口的端口号恰好是本进程几秒前
    /// 某条已关闭连接的对端端口时，连它的新连接会被配到旧连接的流上，`connectx` 报「地址已被占用」。
    /// 只对这一种错误重来；被拒绝和别的错原样抛，超时抛 `ContractTimeout`（调用方说成违约）。
    ///
    /// - connect: 怎么连。不给就是 `fabric.connect(to:)`；要带路由约束之类的由调用方给。
    private static func connectToOwnListener(
        on fabric: any TransportFabric, patience: Double, host: String,
        listener: inout any TransportListener, port: inout UInt16, replaced: inout Int, what: String,
        connect: (@Sendable (TransportEndpoint) async throws -> any Transport)?
    ) async throws -> any Transport {
        let dial = connect ?? { try await fabric.connect(to: $0) }
        while true {
            let target = port
            do {
                return try await within(patience, what) {
                    try await dial(TransportEndpoint("\(host):\(target)"))
                }
            } catch let error as TransportError where error == .addressInUse {
                guard replaced < addressInUseRetries else {
                    throw ContractViolation(
                        "\(what)：连自己开着的监听口，换了 \(replaced) 个监听口，每次 connect 都报「本地地址已被占用」；\(descriptorNote())")
                }
                replaced += 1
                try? await Task.sleep(
                    nanoseconds: UInt64(addressInUsePause(afterAttempt: replaced) * 1_000_000_000))
                let fresh = try listenOnAReplacementPort(fabric, host: host)
                let freshPort = await settledPort(of: fresh)
                guard freshPort > 0 else {
                    await close(fresh)
                    throw ContractViolation("监听器 3 秒内一直报不出端口")
                }
                await close(listener)
                listener = fresh
                port = freshPort
                noteAddressInUse(port: target, attempt: replaced, movedTo: freshPort)
            }
        }
    }

    private static func connectToOwnListener(
        _ setup: Setup, host: String = "127.0.0.1", listener: inout any TransportListener,
        port: inout UInt16, replaced: inout Int, what: String
    ) async throws -> any Transport {
        try await connectToOwnListener(
            on: setup.fabric, patience: setup.patience, host: host, listener: &listener, port: &port,
            replaced: &replaced, what: what, connect: nil)
    }

    /// 起一个监听口（端口由系统分配）并连上它，交回监听口、它的端口和连出去的那一头。
    ///
    /// 连接报「本地地址已被占用」时照 `connectToOwnListener` 换监听口重来，所以交回来的端口不一定是系统
    /// 分的那一个。别的错原样抛（超时说成违约），抛之前把监听口关掉。
    ///
    /// 契约之外的用例要「连自己刚开的监听口」时也用它：同一种撞法在哪个用例里都一样，各自直接连的话撞一次
    /// 就败。
    ///
    /// - patience: 一次连接最多等多少秒。
    /// - connect: 怎么连。不给就是 `fabric.connect(to:)`；要带路由约束之类的由调用方给。
    public static func listenAndConnect(
        on fabric: any TransportFabric, host: String = "127.0.0.1", patience: Double = 10,
        connect: (@Sendable (TransportEndpoint) async throws -> any Transport)? = nil
    ) async throws -> (listener: any TransportListener, port: UInt16, client: any Transport) {
        var listener = try fabric.listen(on: TransportEndpoint("\(host):0"))
        var port = await settledPort(of: listener)
        guard port > 0 else {
            await close(listener)
            throw ContractViolation("监听器 3 秒内一直报不出端口")
        }
        var replaced = 0
        do {
            let client = try await connectToOwnListener(
                on: fabric, patience: patience, host: host, listener: &listener, port: &port,
                replaced: &replaced, what: "connect", connect: connect)
            return (listener, port, client)
        } catch {
            await close(listener)
            if let timeout = error as? ContractTimeout { throw ContractViolation("\(timeout)") }
            throw error
        }
    }

    private static func listenAndConnect(_ setup: Setup, host: String = "127.0.0.1") async throws -> (
        listener: any TransportListener, port: UInt16, client: any Transport
    ) {
        try await listenAndConnect(on: setup.fabric, host: host, patience: setup.patience)
    }

    private static func noteAddressInUse(port: UInt16, attempt: Int, movedTo: UInt16) {
        FileHandle.standardError.write(
            Data(
                "传输契约：连自己刚开的监听口 \(port) 报「本地地址已被占用」，换一个监听口重来（第 \(attempt) 次，换到 \(movedTo)）\n"
                    .utf8))
    }

    private static func tearDown(_ pair: Pair) async {
        await close(pair.client)
        await close(pair.server)
        await close(pair.listener)
    }

    private static func withPair(_ setup: Setup, _ body: (Pair) async throws -> Void) async throws {
        let pair = try await makePair(setup)
        do {
            try await body(pair)
        } catch {
            await tearDown(pair)
            throw error
        }
        await tearDown(pair)
    }

    private static func read(
        _ transport: any Transport, count: Int, _ setup: Setup, seconds: Double? = nil
    ) async throws -> Data {
        do {
            return try await within(seconds ?? setup.patience, "读满 \(count) 字节") {
                var received = Data()
                for await chunk in transport.incoming {
                    received.append(chunk)
                    if received.count >= count { break }
                }
                return received
            }
        } catch let error as ContractTimeout {
            throw ContractViolation("\(error)")
        }
    }

    private static func readToEnd(
        _ transport: any Transport, _ setup: Setup, seconds: Double? = nil
    ) async throws -> Data {
        do {
            return try await within(seconds ?? setup.patience, "读到流结束") {
                var received = Data()
                for await chunk in transport.incoming { received.append(chunk) }
                return received
            }
        } catch let error as ContractTimeout {
            throw ContractViolation("\(error)")
        }
    }

    private static func randomData(_ count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        var data = Data(capacity: count + 8)
        while data.count < count {
            withUnsafeBytes(of: generator.next() as UInt64) { data.append(contentsOf: $0) }
        }
        return data.prefix(count)
    }
}
#endif
