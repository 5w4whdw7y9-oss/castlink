import BrowserReceiver
import CastLinkCore
import CastLinkPorts
import Foundation
import WebSocketCodec
import XCTest

@testable import Simulation

/// 浏览器接收端按来源地址收连接（`Configuration.viewerAdmission`）。
///
/// 这个口把画面推出去、把触控收进来。`Host` / `Origin` 两道检查防的是别的网页借用户的浏览器来连，不防同一个
/// 网络里另一台设备直接打开地址——那一台什么都不用知道就能看、能点。给了判断之后，不收的连接当场关掉：
/// 一个字节都不读、不回，不占连接名额。这里在监听口这一层验；带着编排器的整条路见
/// `BrowserViewerAdmissionScenarioTests`。
///
/// 地址是仿真网络里的（`InMemoryFabric.host`）；真套接字上对端地址报得对不对由传输契约的用例管，
/// 架在真 TCP 上的一条见 `BrowserReceiverOverTCPTests`。
final class BrowserViewerAdmissionTests: XCTestCase {
    private static let endpoint = TransportEndpoint("192.168.1.23:8080")
    private static let host = "192.168.1.23:8080"
    /// 车机（该收的那一台）和同一个网络里的另一台。
    private static let car = "192.168.1.50"
    private static let stranger = "192.168.1.66"

    private actor ViewerCollector {
        private(set) var channels: [any BrowserChannel] = []
        func add(_ channel: any BrowserChannel) { channels.append(channel) }
        func count() -> Int { channels.count }
        func channel(_ index: Int) -> any BrowserChannel { channels[index] }
    }

    private struct Server: Sendable {
        let fabric: InMemoryFabric
        let listener: BrowserHTTPListener
        let viewers: ViewerCollector
        let notes: RecordingNotes

        /// 接收端记过的「没收」：每条写成「名字=值」的一串。
        var rejections: [[String]] {
            notes.notes(about: "browser.viewer.rejected").map { note in
                note.fields.map { "\($0.name)=\($0.value)" }
            }
        }
    }

    private func makeServer(
        _ admission: PeerAdmission?, maxConnections: Int = 32
    ) throws -> Server {
        let clock = VirtualClock()
        let fabric = InMemoryFabric(clock: clock)
        let notes = RecordingNotes()
        let listener = BrowserHTTPListener(
            listener: try fabric.listen(on: Self.endpoint), clock: clock,
            configuration: BrowserHTTPListener.Configuration(
                maxConnections: maxConnections, viewerAdmission: admission), notes: notes)
        let viewers = ViewerCollector()
        Task { for await channel in listener.viewers { await viewers.add(channel) } }
        addTeardownBlock { await listener.close() }
        return Server(fabric: fabric, listener: listener, viewers: viewers, notes: notes)
    }

    /// 从 `address` 连过来（nil：底层报不出地址的那种连接）。
    private func connect(_ server: Server, from address: String?) async throws -> any Transport {
        try await server.fabric.connect(to: Self.endpoint, from: address)
    }

    /// 从 `address` 发一个取接收页的请求，读到对面关连接为止，返回收到的全部字节。
    private func bytesAnswered(_ server: Server, from address: String?) async throws -> Data {
        let transport = try await connect(server, from: address)
        try await transport.send(Data("GET / HTTP/1.1\r\nHost: \(Self.host)\r\nAccept: */*\r\n\r\n".utf8))
        return try await withTimeout("\(address ?? "没有地址的连接")：读到对面关连接") {
            var received = Data()
            for await chunk in transport.incoming { received.append(chunk) }
            return received
        }
    }

    private func openWebSocket(_ server: Server, from address: String?) async throws -> WebSocketClientChannel
    {
        let transport = try await connect(server, from: address)
        return try await withTimeout("WebSocket 握手") {
            try await WebSocketClientChannel.connect(
                over: transport, host: Self.host, origin: "http://\(Self.host)", random: DeterministicRandom()
            )
        }
    }

    // MARK: 收谁、不收谁

    /// 不收的那一台：连接被关，一个字节都没回它（不是 403——连它发的请求都没读）。该收的照常拿到页面、
    /// 连得上推流。
    func testAStrangerIsClosedWithoutAnAnswerAndTheCarIsServed() async throws {
        let server = try makeServer(PeerAdmissions.only([Self.car]))

        let answered = try await bytesAnswered(server, from: Self.stranger)
        XCTAssertEqual(answered.count, 0, "没收的连接一个字节都不回")
        XCTAssertEqual(server.rejections, [["port=http", "from=\(Self.stranger)", "n=1"]])

        let page = try await bytesAnswered(server, from: Self.car)
        XCTAssertTrue(String(decoding: page.prefix(15), as: UTF8.self).hasPrefix("HTTP/1.1 200"), "车机拿到接收页")
        let viewer = try await openWebSocket(server, from: Self.car)
        try await waitUntil("车机成了观众") { await server.viewers.count() == 1 }
        XCTAssertEqual(server.rejections.count, 1, "车机的连接一条都没被拒")
        await viewer.close()
    }

    /// 不收的那一台也升级不成推流连接：握手等不到应答，观众一个都不多。
    func testAStrangerCannotBecomeAViewer() async throws {
        let server = try makeServer(PeerAdmissions.only([Self.car]))
        do {
            _ = try await openWebSocket(server, from: Self.stranger)
            XCTFail("陌生人不该连得上推流")
        } catch {}
        let count = await server.viewers.count()
        XCTAssertEqual(count, 0)
    }

    /// 没给判断：谁都收，报不出地址的也收（和原来一样），什么都不记。
    func testWithoutAnAdmissionEveryoneIsServed() async throws {
        let server = try makeServer(nil)
        for address in [Self.stranger, Self.car, nil] {
            let page = try await bytesAnswered(server, from: address)
            XCTAssertTrue(String(decoding: page.prefix(15), as: UTF8.self).hasPrefix("HTTP/1.1 200"))
        }
        XCTAssertEqual(server.rejections, [])
    }

    /// 现成的几道判断不收报不出地址的连接。
    func testAConnectionWhoseAddressCannotBeToldIsClosed() async throws {
        let server = try makeServer(PeerAdmissions.only([Self.car]))
        let answered = try await bytesAnswered(server, from: nil)
        XCTAssertEqual(answered.count, 0)
        XCTAssertEqual(server.rejections, [["port=http", "from=unknown", "n=1"]])
    }

    /// 调试时的接法：只收回环地址——数据线转发进来的那一头连得上，同一个 Wi‑Fi 上的别的设备够不着。
    func testLoopbackOnlyServesWhatComesOverTheCableAndNobodyOnTheNetwork() async throws {
        let server = try makeServer(PeerAdmissions.loopbackOnly)
        let viewer = try await openWebSocket(server, from: "127.0.0.1")
        try await waitUntil("回环地址来的成了观众") { await server.viewers.count() == 1 }
        for address in [Self.car, Self.stranger] {
            let answered = try await bytesAnswered(server, from: address)
            XCTAssertEqual(answered.count, 0, "\(address) 不该连得上")
        }
        XCTAssertEqual(server.rejections.count, 2)
        await viewer.close()
    }

    // MARK: 来得再多

    /// 被拒的不占连接名额：名额只有 2 个，陌生人连上 30 条，车机的两个观众照样连得上；第三个才是超了名额。
    func testRejectedConnectionsDoNotUseUpTheConnectionLimit() async throws {
        let server = try makeServer(PeerAdmissions.only([Self.car]), maxConnections: 2)
        var knocks: [any Transport] = []
        for _ in 0..<30 { knocks.append(try await connect(server, from: Self.stranger)) }

        let first = try await openWebSocket(server, from: Self.car)
        let second = try await openWebSocket(server, from: Self.car)
        try await waitUntil("车机的两个观众") { await server.viewers.count() == 2 }
        do {
            _ = try await openWebSocket(server, from: Self.car)
            XCTFail("第三个超了名额")
        } catch {}
        XCTAssertEqual(server.listener.rejectedViewers, 30)
        for knock in knocks {
            try await withTimeout("陌生人的连接被关掉") { for await _ in knock.incoming {} }
        }
        await first.close()
        await second.close()
    }

    /// 反复来连：数是全的，记的只有头 8 条和每满 100 条的那一条。
    func testAFloodOfStrangersIsNotedSparingly() async throws {
        let server = try makeServer(PeerAdmissions.only([Self.car]))
        for _ in 0..<120 {
            let knock = try await connect(server, from: Self.stranger)
            try await withTimeout("陌生人的连接被关掉") { for await _ in knock.incoming {} }
        }
        XCTAssertEqual(server.rejections.map { $0[2] }, (1...8).map { "n=\($0)" } + ["n=100"])
        XCTAssertEqual(server.listener.rejectedViewers, 120)
    }

    // MARK: 判断什么时候问

    /// 每来一条连接问一次，只在它来的时候问：判断后来改了主意，已经在看的观众不动，新来的照新的办。
    func testTheAdmissionIsAskedOncePerConnectionWhenItArrives() async throws {
        let open = Flag(true)
        let server = try makeServer({ _ in open.value })
        let viewer = try await openWebSocket(server, from: Self.car)
        try await waitUntil("观众进来了") { await server.viewers.count() == 1 }

        open.set(false)
        let answered = try await bytesAnswered(server, from: Self.car)
        XCTAssertEqual(answered.count, 0, "判断改了主意之后来的不收")
        // 已经在看的那位照常收得到东西。
        let received = Flag(false)
        Task {
            for await message in viewer.incoming {
                if case .binary = message { received.set(true) }
            }
        }
        try await server.viewers.channel(0).send(.binary(Data([7])))
        try await waitUntil("已经在看的观众照常收到画面") { received.value }
        await viewer.close()
    }

    // MARK: 收尾

    /// 陌生人一条接一条连着的时候关监听口：关得掉，陌生人的每一条都有下文（被拒，或者被关）。
    func testClosingWhileStrangersKeepKnockingLeavesNobodyHanging() async throws {
        let server = try makeServer(PeerAdmissions.only([Self.car]))
        let knocked = Counter()
        let fabric = server.fabric
        let knockers = (0..<3).map { _ in
            Task {
                // 监听口关了之后连不上（抛错），这一个就收工。
                while let knock = try? await fabric.connect(to: Self.endpoint, from: Self.stranger) {
                    knocked.add()
                    for await _ in knock.incoming {}
                }
            }
        }
        try await waitUntil("陌生人已经连了好一阵") { knocked.count >= 60 }
        try await withTimeout("关监听口") { await server.listener.close() }
        try await withTimeout("陌生人都收工了") { for knocker in knockers { await knocker.value } }
    }

    // MARK: 经接收端（Sink）给判断

    /// 从 `BrowserReceiverSink.http` 给的判断一路到监听口；起监听时记一笔「挑不挑来源」，被拒的记到运行环境
    /// 的诊断里。
    func testTheSinkPassesTheAdmissionDownAndNotesIt() async throws {
        for screens in [true, false] {
            let fabric = InMemoryFabric()
            let notes = RecordingNotes()
            let env = RuntimeEnv(
                clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric, notes: notes)
            let sink = BrowserReceiverSink.http(
                port: 8080, bind: "192.168.1.23",
                configuration: BrowserHTTPListener.Configuration(
                    viewerAdmission: screens ? PeerAdmissions.only([Self.car]) : nil))
            let peer = DiscoveredPeer(id: "browser-receiver", name: "browser", sinkID: sink.id)
            let session = try await sink.connect(to: peer, env: env)
            XCTAssertEqual(
                notes.notes(about: "browser.receiver.listening").map { note in
                    note.fields.map { "\($0.name)=\($0.value)" }
                }, [["port=8080", "viewerAdmission=\(screens ? 1 : 0)"]])

            let knock = try await fabric.connect(to: Self.endpoint, from: Self.stranger)
            try await knock.send(Data("GET / HTTP/1.1\r\nHost: \(Self.host)\r\n\r\n".utf8))
            let answered = try await withTimeout("读到对面关连接") { () -> Data in
                var received = Data()
                for await chunk in knock.incoming { received.append(chunk) }
                return received
            }
            XCTAssertEqual(answered.isEmpty, screens, screens ? "挑来源：陌生人没有应答" : "不挑：陌生人拿到页面")
            XCTAssertEqual(notes.notes(about: "browser.viewer.rejected").count, screens ? 1 : 0)
            await session.teardown()
        }
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Bool
        init(_ value: Bool) { stored = value }
        var value: Bool { lock.withLock { stored } }
        func set(_ value: Bool) { lock.withLock { stored = value } }
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func add() { lock.withLock { value += 1 } }
        var count: Int { lock.withLock { value } }
    }
}
