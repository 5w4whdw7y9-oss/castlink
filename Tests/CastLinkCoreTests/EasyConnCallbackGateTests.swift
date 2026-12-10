import CastLinkCore
import CastLinkPorts
import EasyConnProtocol
import EasyConnSink
import Foundation
import Simulation
import XCTest

/// 反连进来的连接只认被邀请的那台车机（`callbackAdmission`，由组合根打开；这里的用例除了标明的都开着）。
///
/// 三个监听口开着的那几秒里，同一个网络上谁都连得进来；握手把先连进来的当成车机。所以别的地址连进来的
/// 关掉、记一笔，握手照常等车机。底层报不出对端地址、或者邀请的不是 IPv4 地址时无从判断，照单全收。
/// 「谁先连进来」不靠抢时间：三个监听口开好之后、第一个邀请发出去之前，先让陌生主机连进来排在前头。
final class EasyConnCallbackGateTests: XCTestCase {
    private static let carAddress = "192.168.43.1"
    private static let strangerAddress = "192.168.43.77"

    private struct Rig {
        let wire = InMemoryFabric()
        let fabric: IntrudedFabric
        let clock = VirtualClock()
        let notes = RecordingNotes()
        let env: RuntimeEnv
        let peer: DiscoveredPeer

        /// - Parameters:
        ///   - host: 被邀请的车机地址；默认是一个 IPv4 地址，也可以给主机名。
        ///   - listenersCloseWhatWasNotTaken: 为 true 时在 `InMemoryFabric` 外包一层 `FaultInjectingFabric`；
        ///     两者现均经 `AcceptBacklog` 在监听口关闭时一并关闭已接入但尚未 accept 的连接（与真套接字行为一致）。
        init(host: String = EasyConnCallbackGateTests.carAddress, listenersCloseWhatWasNotTaken: Bool = false)
        {
            peer = DiscoveredPeer(id: "\(host):10930", name: "亿连车机", sinkID: SinkID("easyconn.reverse"))
            let network: any TransportFabric =
                listenersCloseWhatWasNotTaken ? FaultInjectingFabric(wire, clock: clock) : wire
            fabric = IntrudedFabric(network, invite: TransportEndpoint(peer.id))
            env = RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: fabric, notes: notes)
        }

        var carEndpoint: TransportEndpoint { TransportEndpoint(peer.id) }

        /// 起一台车机，它的反连从 `address` 发起；给 nil 就是说不出来源地址的连接。
        func startCar(at address: String? = EasyConnCallbackGateTests.carAddress) {
            let car = VirtualEasyConnCar(inviteEndpoint: carEndpoint, pullCount: 1)
            let network: any TransportFabric = address.map { wire.host($0) } ?? wire
            car.start(env: RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: network))
        }

        /// 一台只答应邀请、从不连回来的车机。
        func startCarThatOnlyAnswers() {
            wire.serve(carEndpoint) { invite in
                Task {
                    guard (try? await ChannelReader(invite).nextBusiness()) != nil else { return }
                    try? await invite.send(
                        EasyConnFraming.business(0x7000_0011, Data(#"{"status":true}"#.utf8)))
                }
            }
        }

        /// 第一个邀请发出去之前，`address` 上的主机依次连进这些口，排在车机前头。连业务口的还说了开场白
        /// （`0x10000`）：要是被当成了车机，它会收到应答。
        func intrude(from address: String = EasyConnCallbackGateTests.strangerAddress, on ports: [Int])
            -> Strangers
        {
            intrude(ports.map { (from: address, port: $0) })
        }

        /// 同上，各条从各自的地址来，按给的先后连进去。
        func intrude(_ callers: [(from: String, port: Int)]) -> Strangers {
            let strangers = Strangers()
            let wire = self.wire
            fabric.beforeTheFirstInvite {
                for caller in callers {
                    guard
                        let transport = try? await wire.host(caller.from).connect(
                            to: TransportEndpoint("phone:\(caller.port)"))
                    else { continue }
                    if caller.port == 10922 { try? await transport.send(EasyConnFraming.business(0x10000)) }
                    strangers.add(transport)
                }
            }
            return strangers
        }

        /// 作废的连接各记的一笔，按先后：「端口 第几条」。
        var stale: [String] {
            notes.notes(about: "easyconn.callback.stale").map {
                "\($0["port"] ?? "?") \($0["n"] ?? "?")"
            }
        }

        /// - Parameter admission: 默认给的是「只认被邀请的地址」（组合根对车机这条路给的那个）；nil 是宿自己的默认。
        func sink(
            handshakeMillis: UInt64 = 30_000,
            admission: EasyConnCallbackAdmission? = EasyConnReverseSink.admitsOnlyTheInvitedAddress
        ) -> EasyConnReverseSink {
            EasyConnReverseSink(
                handshakeTimeoutNanos: handshakeMillis * 1_000_000, livenessTimeout: nil,
                callbackAdmission: admission)
        }

        func connect(_ sink: EasyConnReverseSink, _ what: String) async throws -> any SinkSession {
            let (peer, env) = (self.peer, self.env)
            return try await withTimeout(what, seconds: 10) { try await sink.connect(to: peer, env: env) }
        }

        /// 被挡掉的连接各记的一笔，按先后：「端口 来源地址」。
        var rejections: [String] {
            notes.notes(about: "easyconn.callback.rejected").map {
                "\($0["port"] ?? "?") \($0["from"] ?? "?")"
            }
        }
    }

    /// 这些陌生连接都连进去过，都被对面关掉了，关之前一个字节也没收到。
    private func assertShutOut(
        _ strangers: Strangers, count: Int, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let all = strangers.all
        XCTAssertEqual(all.count, count, "陌生主机连进去了这么多条", file: file, line: line)
        for transport in all {
            let received = try await withTimeout("陌生连接被对面关掉", seconds: 10) { () -> Data in
                var bytes = Data()
                for await chunk in transport.incoming { bytes.append(chunk) }
                return bytes
            }
            XCTAssertEqual(received, Data(), "没有人应它", file: file, line: line)
        }
    }

    // MARK: - 别的地址连进来

    /// 别的主机抢在车机前头连进业务口：关掉、记一笔（哪个口、从哪儿来），握手接着等到车机，照常连上；
    /// 「连上了」的记录里写着挡掉过 1 条。
    func testAStrangerAheadOfTheCarIsShutOutAndTheCarStillGetsThrough() async throws {
        let rig = Rig()
        rig.startCar()
        let strangers = rig.intrude(on: [10922])

        let session = try await rig.connect(rig.sink(), "陌生主机在前，车机在后")
        try await assertShutOut(strangers, count: 1)
        XCTAssertEqual(rig.rejections, ["10922 \(Self.strangerAddress)"])
        let rejected = rig.notes.notes(about: "easyconn.callback.rejected")
        XCTAssertEqual(rejected.first?["peer"], rig.peer.id)
        let connected = rig.notes.notes(about: "easyconn.connected")
        XCTAssertEqual(connected.first?["rejectedCallbacks"], "1")
        await session.teardown()
    }

    /// 来源不在局域网里（公网、运营商内网）的，只记 `<non-lan>`，不写地址。
    func testAStrangerFromOutsideTheLocalNetworkIsNotWrittenOut() async throws {
        let rig = Rig()
        rig.startCar()
        let strangers = rig.intrude(from: "100.72.1.9", on: [10922])

        let session = try await rig.connect(rig.sink(), "运营商内网的地址在前，车机在后")
        try await assertShutOut(strangers, count: 1)
        XCTAssertEqual(rig.rejections, ["10922 <non-lan>"])
        await session.teardown()
    }

    /// 控制口和画面口也一样把关：各有一条陌生连接排在车机前头，都关掉，按握手走到的先后各记一笔。
    func testStrangersOnTheControlAndVideoPortsAreShutOutToo() async throws {
        let rig = Rig()
        rig.startCar()
        let strangers = rig.intrude(on: [10710, 10711])

        let session = try await rig.connect(rig.sink(), "控制口、画面口上各有一条陌生连接")
        try await assertShutOut(strangers, count: 2)
        XCTAssertEqual(
            rig.rejections, ["10711 \(Self.strangerAddress)", "10710 \(Self.strangerAddress)"])
        XCTAssertEqual(rig.notes.notes(about: "easyconn.connected").first?["rejectedCallbacks"], "2")
        XCTAssertEqual(rig.stale, [], "陌生的归门挡，不算「作废」")
        await session.teardown()
    }

    // MARK: - 被邀请的那台自己先到的连接

    /// 被邀请的那台车机自己的连接，要是比这一次的业务口第二条还早连在控制口、视频口上，不可能是这一次的
    /// ——车机严格分阶段反连，业务口两条握完才连控制口，控制口握完才连视频口。那是它上一次会话留下的
    /// （它那头还在重建画面的口）。作废：关掉、一个字节不应，各记一笔 `easyconn.callback.stale`（哪个口、
    /// 第几条）；不算「被门挡掉」（它是该接的那一方）。握手用后到的、真的那几条照常走完。
    ///
    /// 不作废的话握手按「谁排在前头」取，取到的就是它，真的那条排在后面没人理。
    func testTheCarsOwnConnectionsThatCameBeforeTheBusinessPortsAreStale() async throws {
        let rig = Rig()
        rig.startCar()
        let leftovers = rig.intrude(from: Self.carAddress, on: [10711, 10710])

        let session = try await rig.connect(rig.sink(), "先到的作废，照常连上")
        try await assertShutOut(leftovers, count: 2)
        XCTAssertEqual(rig.stale, ["10711 1", "10710 2"])
        XCTAssertEqual(rig.rejections, [], "是被邀请的那台连的，不是门挡的")
        XCTAssertEqual(rig.notes.notes(about: "easyconn.connected").first?["rejectedCallbacks"], "0")
        await session.teardown()
    }

    /// 先到的里头，陌生的照旧由门挡（计数、记一笔），被邀请的那台连的才算「作废」——两样分开数。
    func testAmongEarlyConnectionsStrangersGoToTheGateAndOnlyTheCarsOwnCountAsStale() async throws {
        let rig = Rig()
        rig.startCar()
        let early = rig.intrude([
            (from: Self.strangerAddress, port: 10711), (from: Self.carAddress, port: 10711),
            (from: Self.carAddress, port: 10711),
        ])

        let session = try await rig.connect(rig.sink(), "控制口上先到了三条：一条陌生的、两条车机自己的")
        try await assertShutOut(early, count: 3)
        XCTAssertEqual(rig.rejections, ["10711 \(Self.strangerAddress)"])
        XCTAssertEqual(rig.stale, ["10711 1", "10711 2"])
        await session.teardown()
    }

    /// 反复来连的：只为头 3 条各记一笔，其余的照样关掉、只计数。
    func testOnlyTheFirstFewRejectionsAreNotedButAllAreCounted() async throws {
        let rig = Rig()
        rig.startCar()
        let strangers = rig.intrude(on: [10922, 10922, 10922, 10922, 10922])

        let session = try await rig.connect(rig.sink(), "五条陌生连接在前")
        try await assertShutOut(strangers, count: 5)
        XCTAssertEqual(rig.rejections.count, 3)
        XCTAssertEqual(rig.notes.notes(about: "easyconn.connected").first?["rejectedCallbacks"], "5")
        await session.teardown()
    }

    /// 只有陌生主机连进来、车机没有连回来：陌生连接不算「车机连回来了」，到握手时限报的仍是
    /// 「答应了却没有反连」，记录里写着挡掉过 1 条——真车要是从另一个地址连回来，从这里看得出来。
    func testStrangersDoNotCountAsTheCarCallingBack() async throws {
        let rig = Rig()
        rig.startCarThatOnlyAnswers()
        let strangers = rig.intrude(on: [10922])

        let (peer, env, sink) = (rig.peer, rig.env, rig.sink(handshakeMillis: 400))
        let connecting = Task { try await sink.connect(to: peer, env: env) }
        let clock = rig.clock
        // 邀请已被答应、陌生连接已被挡掉，宿在等车机：时钟上是握手时限和重发邀请的间隔。
        try await waitUntil("宿在等反连", timeoutSeconds: 10) {
            clock.pendingDelays == [.milliseconds(400), .milliseconds(500)]
        }
        try await assertShutOut(strangers, count: 1)
        rig.clock.advance(by: .milliseconds(400))
        do {
            _ = try await withTimeout("车机一直没连回来", seconds: 10) { try await connecting.value }
            XCTFail("车机没有反连，不该连上")
        } catch let error as SinkConnectError {
            XCTAssertEqual(error, .invitedButNoCallback(invitesSent: 1, invitesAccepted: 1))
        }
        XCTAssertEqual(rig.rejections, ["10922 \(Self.strangerAddress)"])
        let missing = rig.notes.notes(about: "easyconn.callback.missing")
        XCTAssertEqual(missing.first?["rejectedCallbacks"], "1")
    }

    /// 握手还没轮到的口上的陌生连接：没有人去取它，所以不过门、不计数；监听口关闭时由监听口关掉，
    /// 对端不会一直挂着。（握手只在轮到某个口时才从它取连接，见 `GatedListener`。）
    func testAStrangerOnAPortTheHandshakeNeverReachedIsClosedWithTheListener() async throws {
        let rig = Rig(listenersCloseWhatWasNotTaken: true)
        rig.startCarThatOnlyAnswers()
        let strangers = rig.intrude(on: [10710])

        let (peer, env, sink) = (rig.peer, rig.env, rig.sink(handshakeMillis: 400))
        let connecting = Task { try await sink.connect(to: peer, env: env) }
        let clock = rig.clock
        try await waitUntil("宿在等反连", timeoutSeconds: 10) {
            clock.pendingDelays == [.milliseconds(400), .milliseconds(500)]
        }
        rig.clock.advance(by: .milliseconds(400))
        _ = try await withTimeout("握手到时限", seconds: 10) { await connecting.result }
        try await assertShutOut(strangers, count: 1)
        XCTAssertEqual(rig.rejections, [], "没轮到这个口，这条连接没过门")
        XCTAssertEqual(rig.notes.notes(about: "easyconn.callback.missing").first?["rejectedCallbacks"], "0")
    }

    /// 握手之后控制口、画面口的监听由会话留着（车机的投屏应用回到前台时往上面连新的）。别的地址这时连进来，
    /// 照样先过这道门：关掉、记一笔，不会被当成车机新连上的画面连接。
    func testAStrangerDuringTheSessionIsShutOutToo() async throws {
        let rig = Rig()
        rig.startCar()
        let session = try await rig.connect(rig.sink(), "连上车机")
        XCTAssertEqual(rig.rejections, [])

        let strangers = Strangers()
        for port in [10711, 10710] {
            strangers.add(
                try await rig.wire.host(Self.strangerAddress).connect(to: TransportEndpoint("phone:\(port)")))
        }
        try await assertShutOut(strangers, count: 2)
        XCTAssertEqual(
            rig.rejections.sorted(),
            ["10710 \(Self.strangerAddress)", "10711 \(Self.strangerAddress)"])
        let sessionSaw = rig.notes.topics.filter {
            $0.hasPrefix("easyconn.mirror.") || $0 == "easyconn.connection.refused"
        }
        XCTAssertEqual(sessionSaw, [], "没有轮到会话去认它是不是车机，更没有换掉车机的连接")
        await session.teardown()
    }

    // MARK: - 无从判断的情形

    /// 底层报不出对端地址（没有地址概念的传输、包装层没转给里层）：不核对，照常连上。
    func testAConnectionWithNoKnownAddressIsLetIn() async throws {
        let rig = Rig()
        rig.startCar(at: nil)

        let session = try await rig.connect(rig.sink(), "说不出来源地址的车机")
        XCTAssertEqual(rig.rejections, [])
        XCTAssertEqual(rig.notes.notes(about: "easyconn.connected").first?["rejectedCallbacks"], "0")
        await session.teardown()
    }

    /// 邀请发给的是主机名：系统把它解析成了哪个地址这里不知道，不核对，从哪个地址连回来都接。
    func testWhenTheInviteWentToAHostNameAnyAddressIsLetIn() async throws {
        let rig = Rig(host: "car")
        rig.startCar(at: Self.carAddress)

        let session = try await rig.connect(rig.sink(), "按主机名邀请的车机")
        XCTAssertEqual(rig.rejections, [])
        await session.teardown()
    }

    // MARK: - 组合根给的判断

    /// 宿自己的默认是不核对：没给判断时，从别的地址连回来的照接（和加这道门之前一样）。
    func testWithoutAnAdmissionNothingIsChecked() async throws {
        let rig = Rig()
        rig.startCar(at: Self.strangerAddress)

        let session = try await rig.connect(rig.sink(admission: nil), "没给判断")
        XCTAssertEqual(rig.rejections, [])
        XCTAssertEqual(rig.notes.notes(about: "easyconn.connected").first?["rejectedCallbacks"], "0")
        await session.teardown()
    }

    /// 判断可以换：这里换成「只接回环地址」（经数据线转进来的连接就是这样）。车机从回环地址连回来，接；
    /// 从被邀请的那个地址来的反而不接——说明用的是给的判断，不是默认的那个。判断拿到的是对端地址和
    /// 被邀请的端点原文。
    func testTheCompositionRootCanDecideWhoIsLetIn() async throws {
        let rig = Rig()
        rig.startCar(at: "127.0.0.1")
        let strangers = rig.intrude(from: Self.carAddress, on: [10922])
        let asked = Asked()

        let sink = rig.sink(admission: { peerAddress, invited in
            asked.add("\(peerAddress ?? "nil") \(invited)")
            return peerAddress == "127.0.0.1"
        })
        let session = try await rig.connect(sink, "只接回环地址")
        try await assertShutOut(strangers, count: 1)
        XCTAssertEqual(rig.rejections, ["10922 \(Self.carAddress)"])
        XCTAssertEqual(asked.all.first, "\(Self.carAddress) \(rig.peer.id)")
        XCTAssertEqual(
            asked.all.dropFirst().first, "127.0.0.1 \(rig.peer.id)", "挡掉一条之后接着问下一条")
        XCTAssertEqual(asked.all.count, 5, "一条被挡的，四条交给握手的，各问一次")
        await session.teardown()
    }

    // MARK: - 「只认被邀请的地址」这个判断

    func testAdmittingOnlyTheInvitedAddressComparesAddressesNotSpellings() {
        let admits = EasyConnReverseSink.admitsOnlyTheInvitedAddress
        let invited = "192.168.43.1:10930"
        XCTAssertTrue(admits("192.168.43.1", invited), "被邀请的地址")
        XCTAssertFalse(admits("192.168.43.77", invited), "同一网段上的另一台")
        XCTAssertFalse(admits("192.168.43.10", invited), "前缀相同的另一个地址")
        XCTAssertFalse(admits("fe80::1", invited), "不是 IPv4 地址，不可能是被邀请的那个")
        XCTAssertTrue(admits("::ffff:192.168.43.1", invited), "经双栈套接字进来的写法")
        XCTAssertTrue(admits("::FFFF:192.168.43.1", invited), "大小写不论")
        XCTAssertTrue(admits("192.168.43.1", "192.168.043.001:10930"), "手写地址里多出来的 0 不算不同")
        XCTAssertFalse(admits("192.168.43.2", "192.168.043.001:10930"))
        XCTAssertTrue(admits(nil, invited), "报不出对端地址：无从判断")
        XCTAssertTrue(admits("192.168.43.77", "car:10930"), "邀请的是主机名：无从判断")
        XCTAssertTrue(admits("192.168.43.77", "car.local:10930"))
        XCTAssertTrue(admits("192.168.43.77", "1.2.3:10930"), "不成 IPv4 地址的写法：无从判断")
    }
}

/// 陌生主机连进去的那些连接（它们自己这一头）。
private final class Strangers: @unchecked Sendable {
    private let lock = NSLock()
    private var connected: [any Transport] = []

    func add(_ transport: any Transport) { lock.withLock { connected.append(transport) } }
    var all: [any Transport] { lock.withLock { connected } }
}

/// 判断被问到的每一次，按先后。
private final class Asked: @unchecked Sendable {
    private let lock = NSLock()
    private var questions: [String] = []

    func add(_ question: String) { lock.withLock { questions.append(question) } }
    var all: [String] { lock.withLock { questions } }
}

/// 包在网络外面的一层，给宿用：第一次连邀请口之前先做一件事（那时三个监听口已经开好）。
/// 其余原样交给里面那张网。
private final class IntrudedFabric: TransportFabric, @unchecked Sendable {
    private let inner: any TransportFabric
    private let invite: TransportEndpoint
    private let lock = NSLock()
    private var intrusion: (@Sendable () async -> Void)?

    init(_ inner: any TransportFabric, invite: TransportEndpoint) {
        self.inner = inner
        self.invite = invite
    }

    func beforeTheFirstInvite(_ intrusion: @escaping @Sendable () async -> Void) {
        lock.withLock { self.intrusion = intrusion }
    }

    func listen(on endpoint: TransportEndpoint) throws -> any TransportListener {
        try inner.listen(on: endpoint)
    }

    func connect(to endpoint: TransportEndpoint) async throws -> any Transport {
        try await connect(to: endpoint, route: .any)
    }

    func connect(to endpoint: TransportEndpoint, route: RouteHint) async throws -> any Transport {
        if endpoint.id == invite.id {
            let pending = lock.withLock { () -> (@Sendable () async -> Void)? in
                defer { intrusion = nil }
                return intrusion
            }
            await pending?()
        }
        return try await inner.connect(to: endpoint, route: route)
    }
}
