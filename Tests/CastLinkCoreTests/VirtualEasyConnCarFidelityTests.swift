import CastLinkCore
import CastLinkPorts
import EasyConnProtocol
import EasyConnSink
import Foundation
import XCTest

@testable import Simulation

/// 手写的最小手机端：发邀请，按真线次序接住虚拟车机回连的四条通道并答完握手，之后每条通道交给用例摆布
/// （只断其中一条、不应答拉帧……）。与 `EasyConnReverseEdgeTests.bringUpCar`（手写车机 ↔ 真 Sink）
/// 方向相反：这里核的是虚拟车机自己的行为。
private struct PhoneSide: Sendable {
    struct Channel: Sendable {
        let name: String
        let transport: any Transport
        let reader: ChannelReader
    }

    struct HandshakeError: Error, CustomStringConvertible {
        let description: String
    }

    let c2p: Channel
    let p2c: Channel
    let ctrl: Channel
    let media: Channel

    var all: [Channel] { [c2p, p2c, ctrl, media] }

    /// - Parameters:
    ///   - phoneInfo: 手机在握手的 `0x10011` 里报的那段 JSON；不给就是空体。
    ///   - afterBusiness: 业务口两条握完手、车机还没来连控制口时做的事（给的是业务口第一条）。
    static func bringUp(
        _ fabric: InMemoryFabric, streamWidth: Int = 1904, streamHeight: Int = 672, phoneInfo: Data = Data(),
        afterBusiness: (@Sendable (Channel) async throws -> Void)? = nil
    ) async throws -> PhoneSide {
        try await withTimeout("手机端与虚拟车机握手", seconds: 10) {
            let listeners = try Listeners(fabric)
            let early = try await upToTheControlHeartbeat(
                listeners, fabric, streamWidth: streamWidth, streamHeight: streamHeight, phoneInfo: phoneInfo,
                afterBusiness: afterBusiness)
            let ctrl = early.ctrl
            try await ctrl.transport.send(EasyConnFraming.control(0x41))
            try expect(0x70, try await ctrl.reader.nextControl(), "启动")
            try await ctrl.transport.send(EasyConnFraming.control(0x71))
            // 车机在控制口握手（配置、心跳、启动）走完之后才连视频口。
            var mediaConnections = listeners.media.connections.makeAsyncIterator()
            let media = try channel("media", await mediaConnections.next())
            // 四条都接住了，监听口放掉（真手机端也是这样），同一个网络上才能再握一次手。
            await listeners.close()
            return PhoneSide(c2p: early.c2p, p2c: early.p2c, ctrl: ctrl, media: media)
        }
    }

    /// 握手走到车机在控制口上发心跳为止：手机还没应答这个心跳，视频口车机也还没来连。
    /// 用来核握手半途断连。返回已经接住的三条。
    static func bringUpUntilTheControlHeartbeat(
        _ fabric: InMemoryFabric
    ) async throws -> (c2p: Channel, p2c: Channel, ctrl: Channel) {
        try await withTimeout("手机端与虚拟车机握手到控制口心跳", seconds: 10) {
            let listeners = try Listeners(fabric)
            let early = try await upToTheControlHeartbeat(
                listeners, fabric, streamWidth: 1904, streamHeight: 672)
            await listeners.close()
            return early
        }
    }

    /// 只握业务口两条，控制口、视频口照样听着但不去等。用来核「车机握完业务口就不往下走」的情形。
    /// 返回业务口两条，和一个收尾用的闭包：关掉三个监听口，返回控制口、视频口上一共来过几条连接。
    ///
    /// 来的连接是当场接下来数的。原先是关了监听口之后再去数连接流里剩下的——可监听口一关，没被取走的连接
    /// 就被它关掉、不再从流里出来，那样数永远是 0，「一条都没来连」核了个空。
    static func bringUpBusinessOnly(
        _ fabric: InMemoryFabric
    ) async throws -> (c2p: Channel, p2c: Channel, mirrorConnections: @Sendable () async -> Int) {
        try await withTimeout("手机端与虚拟车机握业务口", seconds: 10) {
            let listeners = try Listeners(fabric)
            let (c2p, p2c) = try await business(listeners, fabric, phoneInfo: Data())
            let arrived = Arrivals()
            let watching = [listeners.ctrl, listeners.media].map { listener in
                Task {
                    for await connection in listener.connections {
                        arrived.add()
                        await connection.close()
                    }
                }
            }
            return (
                c2p, p2c,
                {
                    await listeners.close()
                    for task in watching { await task.value }
                    return arrived.count
                }
            )
        }
    }

    private final class Arrivals: @unchecked Sendable {
        private let lock = NSLock()
        private var arrived = 0
        var count: Int { lock.withLock { arrived } }
        func add() { lock.withLock { arrived += 1 } }
    }

    private struct Listeners {
        let biz: any TransportListener
        let ctrl: any TransportListener
        let media: any TransportListener

        init(_ fabric: InMemoryFabric) throws {
            biz = try fabric.listen(on: TransportEndpoint("phone:10922"))
            ctrl = try fabric.listen(on: TransportEndpoint("phone:10711"))
            media = try fabric.listen(on: TransportEndpoint("phone:10710"))
        }

        func close() async {
            for listener in [biz, ctrl, media] { await listener.close() }
        }
    }

    /// 发邀请，握业务口两条。
    private static func business(
        _ listeners: Listeners, _ fabric: InMemoryFabric, phoneInfo: Data
    ) async throws -> (c2p: Channel, p2c: Channel) {
        try await sendInvite(fabric)

        var bizConnections = listeners.biz.connections.makeAsyncIterator()
        let c2p = try channel("c2p", await bizConnections.next())
        try expect(0x10000, try await c2p.reader.nextBusiness(), "C2P 握手")
        try await c2p.transport.send(EasyConnFraming.business(0x10001))
        try expect(0x10010, try await c2p.reader.nextBusiness(), "车机信息")
        try await c2p.transport.send(EasyConnFraming.business(0x10011, phoneInfo))

        let p2c = try channel("p2c", await bizConnections.next())
        try expect(0x20000, try await p2c.reader.nextBusiness(), "P2C 握手")
        try await p2c.transport.send(EasyConnFraming.business(0x20001))
        return (c2p, p2c)
    }

    private static func upToTheControlHeartbeat(
        _ listeners: Listeners, _ fabric: InMemoryFabric, streamWidth: Int, streamHeight: Int,
        phoneInfo: Data = Data(), afterBusiness: (@Sendable (Channel) async throws -> Void)? = nil
    ) async throws -> (c2p: Channel, p2c: Channel, ctrl: Channel) {
        let (c2p, p2c) = try await business(listeners, fabric, phoneInfo: phoneInfo)
        try await afterBusiness?(c2p)

        var ctrlConnections = listeners.ctrl.connections.makeAsyncIterator()
        let ctrl = try channel("ctrl", await ctrlConnections.next())
        try expect(0x10, try await ctrl.reader.nextControl(), "视频配置")
        let size =
            EasyConnFraming.le(0) + EasyConnFraming.le(UInt32(streamWidth), 2)
            + EasyConnFraming.le(UInt32(streamHeight), 2)
        try await ctrl.transport.send(EasyConnFraming.control(0x11, size))
        try expect(0x40, try await ctrl.reader.nextControl(), "心跳")
        return (c2p, p2c, ctrl)
    }

    /// 发一次邀请并核对应答：车机对每个邀请都回 `0x70000011 {"status":true}`，不论它打不打算反连。
    static func sendInvite(_ fabric: InMemoryFabric) async throws {
        let invite = try await fabric.connect(to: TransportEndpoint("car:10930"))
        try await invite.send(
            EasyConnFraming.business(0x7000_0010, Data(#"{"phoneType":"iOS"}"#.utf8)))
        let reader = ChannelReader(invite)
        let ack = try await withTimeout("车机应答邀请", seconds: 10) { try await reader.nextBusiness() }
        try expect(0x7000_0011, ack, "邀请应答")
        let body = try JSONSerialization.jsonObject(with: ack?.body ?? Data()) as? [String: Bool]
        guard body == ["status": true] else {
            throw HandshakeError(description: "邀请应答的体应是 {\"status\":true}，实际 \(String(describing: body))")
        }
        await invite.close()
    }

    /// 关掉手机这边的全部四条连接（手机主动停止投屏）。
    func hangUp() async {
        for channel in all { await channel.transport.close() }
    }

    private static func channel(_ name: String, _ transport: (any Transport)?) throws -> Channel {
        guard let transport else { throw HandshakeError(description: "没等到车机回连 \(name)") }
        return Channel(name: name, transport: transport, reader: ChannelReader(transport))
    }

    private static func expect(_ command: UInt32, _ packet: EasyConnFraming.Packet?, _ what: String)
        throws
    {
        guard let packet, packet.command == command else {
            throw HandshakeError(
                description: "\(what)：期待命令 0x\(String(command, radix: 16))，实际 \(String(describing: packet))")
        }
    }

    /// 等车机的下一次拉帧请求（视频口上的 0x72）。
    func awaitPull(file: StaticString = #filePath, line: UInt = #line) async throws {
        let reader = media.reader
        let pull = try await withTimeout("等车机的拉帧请求", seconds: 10, file: file, line: line) {
            try await reader.nextControl()
        }
        XCTAssertEqual(pull?.command, 0x72, "视频口上车机只发拉帧请求", file: file, line: line)
    }

    /// 应答一次拉帧；空体就是保活空帧。
    func answerPull(with body: Data) async throws {
        try await media.transport.send(EasyConnFraming.pullFrame(body))
    }
}

/// 车机用的网络：连往 `endpoint` 的头一条连接，建好之后先压着不交给车机，等用例说交（`handOver`）。
/// 对面（手机）那一头这时已经接住了它。之后的连接照常。
private final class HandsOneConnectionOverLate: TransportFabric, @unchecked Sendable {
    private let inner: InMemoryFabric
    private let endpoint: TransportEndpoint
    private let lock = NSLock()
    private var used = false
    private var holding = false
    private let gate: AsyncStream<Void>
    private let open: AsyncStream<Void>.Continuation

    init(_ inner: InMemoryFabric, to endpoint: String) {
        self.inner = inner
        self.endpoint = TransportEndpoint(endpoint)
        (gate, open) = AsyncStream<Void>.makeStream()
    }

    /// 那条连接建好了、正压着。
    var isHolding: Bool { lock.withLock { holding } }

    func handOver() { open.finish() }

    func connect(to endpoint: TransportEndpoint) async throws -> any Transport {
        let transport = try await inner.connect(to: endpoint)
        let first = lock.withLock { () -> Bool in
            guard endpoint == self.endpoint, !used else { return false }
            used = true
            holding = true
            return true
        }
        if first { for await _ in gate {} }
        return transport
    }

    func listen(on endpoint: TransportEndpoint) throws -> any TransportListener {
        try inner.listen(on: endpoint)
    }
}

/// 等到这条连接被车机关掉；等不到算失败（而不是挂住整个套件）。
///
/// - Parameter silently: 车机关它之前不许再往上发任何字节——拆会话就是拆，不该先补发一串触控/按键。
private func expectClosedByCar(
    _ channel: PhoneSide.Channel, _ why: String, silently: Bool = false,
    file: StaticString = #filePath, line: UInt = #line
) async throws {
    let reader = channel.reader
    let what = "\(why)：\(channel.name) 应被车机关掉"
    guard silently else {
        return try await withTimeout(what, seconds: 10, file: file, line: line) {
            await reader.drainUntilClosed()
        }
    }
    let unexpected = try await withTimeout(what, seconds: 10, file: file, line: line) {
        await reader.readExact(1)
    }
    XCTAssertNil(
        unexpected, "\(why)：车机关 \(channel.name) 之前不该再往上发东西", file: file, line: line)
}

/// 发一次邀请，核对车机应答了却一条反连都没来。
///
/// 做法：先在业务口上听着，发邀请，等车机自己记下「这个邀请没执行」，再把监听口关掉数一数来过几条连接。
private func expectInviteIgnored(
    _ fabric: InMemoryFabric, by car: VirtualEasyConnCar, _ why: String,
    file: StaticString = #filePath, line: UInt = #line
) async throws {
    let before = await car.mirror.invitesIgnored
    let listener = try fabric.listen(on: TransportEndpoint("phone:10922"))
    try await PhoneSide.sendInvite(fabric)
    try await waitUntil("\(why)：车机应答后不执行这个邀请", timeoutSeconds: 10, file: file, line: line) {
        await car.mirror.invitesIgnored == before + 1
    }
    await listener.close()
    let arrived = try await withTimeout("关掉监听口后数来过几条连接", seconds: 10, file: file, line: line) {
        var count = 0
        for await connection in listener.connections {
            count += 1
            await connection.close()
        }
        return count
    }
    XCTAssertEqual(arrived, 0, "\(why)：车机不该反连", file: file, line: line)
}

/// 虚拟亿连车机的四个保真开关（都默认关）：任一通道断即拆整条会话、视频口静默超时、按脚本发触控、
/// 断开后一小段时间里的邀请只应答不执行。
final class VirtualEasyConnCarFidelityTests: XCTestCase {
    private static let frame = Data([0, 0, 0, 1, 0x65, 0x88, 0x01])
    private static let measured = VirtualEasyConnCar.measuredVideoSilenceTimeout
    private static let settle = VirtualEasyConnCar.measuredDisconnectSettleTime

    private func env(_ fabric: InMemoryFabric, clock: VirtualClock = VirtualClock()) -> RuntimeEnv {
        RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: fabric)
    }

    // MARK: - 按脚本发触控

    /// 46 条真实报文的体喂进去，控制口上出来的必须逐字节就是那 46 条真实报文，次序不变，
    /// 之后再没有别的——默认那一组触控/按键/实体键/昼夜回传在脚本模式下不发。
    func testScriptedTouchesPutExactlyTheRealPacketsOnTheWire() async throws {
        let real = EasyConnTouchReplayFixture.cases.flatMap(\.packets).map(\.bytes)
        XCTAssertEqual(real.count, 46)
        let fabric = InMemoryFabric()
        let car = VirtualEasyConnCar(
            width: EasyConnTouchReplayFixture.requestedWidth,
            height: EasyConnTouchReplayFixture.requestedHeight,
            pullCount: 1, scriptedTouches: real.map { Data($0.dropFirst(8)) })
        car.start(env: env(fabric))
        let phone = try await PhoneSide.bringUp(fabric)
        try await phone.awaitPull()
        try await phone.answerPull(with: Self.frame)
        try await waitUntil("车机发完脚本") { await car.mirror.repliesSent }

        // 车机此后不再发任何东西：关掉手机这头，把它发过的全部读出来（已到的字节先于流结束交付）。
        await phone.ctrl.transport.close()
        await phone.c2p.transport.close()
        for (index, expected) in real.enumerated() {
            let got = await phone.ctrl.reader.readExact(expected.count)
            XCTAssertEqual(got, expected, "第 \(index) 条应与真实报文逐字节相同")
        }
        let extraOnCtrl = await phone.ctrl.reader.readExact(1)
        XCTAssertNil(extraOnCtrl, "控制口上除了脚本里的 46 条不该再有别的（默认触控/按键）")
        let extraOnC2P = await phone.c2p.reader.readExact(1)
        XCTAssertNil(extraOnC2P, "脚本模式不发默认的实体键/昼夜回传")
    }

    /// 对照：不给脚本时默认那一组照发（上一条「之后再没有别的」因此是有牙的），旧行为不变。
    func testWithoutAScriptTheDefaultRepliesAreSent() async throws {
        let fabric = InMemoryFabric()
        let car = VirtualEasyConnCar(pullCount: 1)
        car.start(env: env(fabric))
        let phone = try await PhoneSide.bringUp(fabric)
        try await phone.awaitPull()
        try await phone.answerPull(with: Self.frame)
        try await waitUntil("车机发完默认回传") { await car.mirror.repliesSent }

        await phone.ctrl.transport.close()
        await phone.c2p.transport.close()
        var onCtrl: [UInt32] = []
        while let packet = try await phone.ctrl.reader.nextControl() { onCtrl.append(packet.command) }
        XCTAssertEqual(onCtrl, [0x20, 0x20], "一次触控 + 一次系统按键")
        var onC2P: [UInt32] = []
        while let packet = try await phone.c2p.reader.nextBusiness() { onC2P.append(packet.command) }
        XCTAssertEqual(onC2P, [EasyConnButton.command, 0x10200], "一次实体键 + 一次昼夜切换")
    }

    /// 虚拟车机在 C2P 上对账：手机回车机请求的包不算（正常回包和「不支持」都算回包，按请求的先后一个
    /// 销一个），手机自己主动发的每一个都记下来——不管当时车机有没有请求在等回包。
    func testTheCarNotesWhateverThePhoneSendsUnaskedOnC2P() async throws {
        let fabric = InMemoryFabric()
        let car = VirtualEasyConnCar(pullCount: 1)
        car.start(env: env(fabric))
        let phone = try await PhoneSide.bringUp(fabric)
        try await phone.awaitPull()
        let c2p = phone.c2p.transport
        // 车机什么都没问，手机自己发了一个心跳。
        try await c2p.send(EasyConnFraming.business(0x7000_0000))

        try await phone.answerPull(with: Self.frame)
        try await waitUntil("车机发完默认回传") { await car.mirror.repliesSent }
        // 车机问了两个（实体键、昼夜），正等回包。手机先又主动发了一个心跳，
        try await c2p.send(EasyConnFraming.business(0x7000_0000))
        // 然后按次序各回一个：实体键回「不支持」，昼夜回正常回包。
        try await c2p.send(EasyConnFraming.business(0x8000_0010))
        try await c2p.send(EasyConnFraming.business(0x10201))
        // 再多回一个：已经没有等着回包的请求了。
        try await c2p.send(EasyConnFraming.business(0x10201))

        await c2p.close()
        try await waitUntil("车机把 C2P 读到头") { await car.mirror.c2pEnded }
        let unsolicited = await car.mirror.unsolicitedC2P
        XCTAssertEqual(unsolicited, [0x7000_0000, 0x7000_0000, 0x10201], "只记手机主动发的那三个")
    }

    /// 脚本里的真实报文经真 Sink 出来。这次点击是在屏幕 (956, 336) 注入的，视图左缘在屏幕 x = 2，
    /// 所以手指在 1904×672 的视图里是第 954 列、第 336 行；线上发的是 952（接收端多减了一次留边偏移 2）。
    /// 发送端把偏移加回去，得到的必须是 954 / 1904。
    func testScriptedRealTapComesOutOfTheSinkAtTheSameSpot() async throws {
        let tap = EasyConnTouchReplayFixture.named("center_952_336").packets
        let fabric = InMemoryFabric()
        let env = env(fabric)
        let car = VirtualEasyConnCar(
            width: EasyConnTouchReplayFixture.requestedWidth,
            height: EasyConnTouchReplayFixture.requestedHeight,
            pullCount: 1, scriptedTouches: tap.map { Data($0.bytes.dropFirst(8)) })
        car.start(env: env)
        let sink = EasyConnReverseSink()
        var peers: [DiscoveredPeer] = []
        for await peer in sink.discover(env: env) { peers.append(peer) }
        let session = try await sink.connect(to: try XCTUnwrap(peers.first), env: env)
        try await session.send(
            .video(VideoFrame(codec: .h264, annexB: Self.frame, ptsNanos: 0, keyframe: true)))

        let touches = try await withTimeout("两条脚本触控经 Sink 到达", seconds: 10) {
            var touches: [TouchEvent] = []
            for await event in session.inputEvents {
                guard case .touch(let touch) = event else { continue }
                touches.append(touch)
                if touches.count == tap.count { break }
            }
            return touches
        }
        XCTAssertEqual(touches.map(\.phase), [.began, .ended])
        XCTAssertEqual(touches.map(\.pointerID), [0, 0])
        for touch in touches {
            XCTAssertEqual(touch.point.x, 954.0 / 1904.0, accuracy: 1e-9)
            XCTAssertEqual(touch.point.y, 336.0 / 672.0, accuracy: 1e-9)
        }
        await session.teardown()
    }

    // MARK: - 任一通道断即拆整条会话

    /// 会话中途（车机正等视频帧）只断四条里的一条，另外三条都要被车机关掉——四条各试一遍。
    /// 而且是直接关：不先在还活着的通道上补发默认的触控/按键/昼夜回传。
    func testDroppingAnyOneChannelMakesTheCarCloseTheRest() async throws {
        for dropped in ["c2p", "p2c", "ctrl", "media"] {
            let fabric = InMemoryFabric()
            let car = VirtualEasyConnCar(pullCount: 1, tearDownAllOnDrop: true)
            car.start(env: env(fabric))
            let phone = try await PhoneSide.bringUp(fabric)
            try await phone.awaitPull()

            for channel in phone.all where channel.name == dropped { await channel.transport.close() }
            for channel in phone.all where channel.name != dropped {
                try await expectClosedByCar(channel, "手机断了 \(dropped)", silently: true)
            }
        }
    }

    /// 握手还没走完就断也算：车机发了心跳，手机不应答、直接关掉控制口，其余三条被车机关掉。
    func testDroppingControlHalfwayThroughTheHandshakeAlsoTearsDown() async throws {
        let fabric = InMemoryFabric()
        let car = VirtualEasyConnCar(pullCount: 1, tearDownAllOnDrop: true)
        car.start(env: env(fabric))
        // 车机发来控制口的心跳，手机不应答、直接关掉控制口。视频口这时车机还没来连（它要等控制口握手走完）。
        let phone = try await PhoneSide.bringUpUntilTheControlHeartbeat(fabric)
        await phone.ctrl.transport.close()

        for channel in [phone.c2p, phone.p2c] {
            try await expectClosedByCar(channel, "握手半途手机断了 ctrl", silently: true)
        }
    }

    /// 没有通道断就什么都不关（脚本走完后会话照常活着）；走完之后再断视频口，其余三条照样被拆。
    func testNothingIsClosedUntilAChannelDropsEvenAfterTheScriptHasRun() async throws {
        let fabric = InMemoryFabric()
        let car = VirtualEasyConnCar(pullCount: 1, tearDownAllOnDrop: true)
        car.start(env: env(fabric))
        let phone = try await PhoneSide.bringUp(fabric)
        try await phone.awaitPull()
        try await phone.answerPull(with: Self.frame)
        try await waitUntil("车机发完默认回传") { await car.mirror.repliesSent }

        // 会话还活着：在 P2C 上请求录车麦，车机照常回执（麦克风数据走 C2P）。
        try await phone.p2c.transport.send(EasyConnFraming.business(EasyConnMicUplink.startCommand))
        let p2cReader = phone.p2c.reader
        let receipt = try await withTimeout("车机回执", seconds: 10) { try await p2cReader.nextBusiness() }
        XCTAssertEqual(receipt?.command, EasyConnMicUplink.startReplyCommand)

        await phone.media.transport.close()
        for channel in [phone.c2p, phone.p2c, phone.ctrl] {
            try await expectClosedByCar(channel, "脚本走完后手机断了 media")
        }
    }

    /// 对照（默认关）：视频口断了，别的几条口没被拆、照常能用；画面没收满，车机也不凭空把默认回传发出来。
    func testWithoutTheSwitchADroppedVideoChannelLeavesTheOthersUp() async throws {
        let fabric = InMemoryFabric()
        let car = VirtualEasyConnCar(pullCount: 1)
        car.start(env: env(fabric))
        let phone = try await PhoneSide.bringUp(fabric)
        try await phone.awaitPull()
        await phone.media.transport.close()

        try await expectTheOtherChannelsUpAndNoRepliesOutOfNowhere(phone, "手机关了视频口")
    }

    // MARK: - 会话被整个断掉的那一下才到手的连接

    /// 视频口的连接已经建好、还没交到车机手里（还没登记进这次会话）的那一下，会话被整个断掉（`dropSession`）：
    /// 这条连接到手之后车机也关掉，然后腾得出手接下一个邀请。
    ///
    /// 原来关的那一遍里没有它：车机拿着这条没人关的视频口接着等画面，一次只办一个邀请的这一档再也不读下一个
    /// 邀请；手机那头把旧连接留着晚点关的话，两头互相等，等满晚关的 10 秒才散（控制器那一包里
    /// 「等第一帧的时候车机整个断了」的两条挤着跑 360 遍里 3 遍卡在这儿）。
    func testAConnectionHandedOverJustAfterTheSessionWasDroppedIsClosedAndTheCarTakesTheNextInvite()
        async throws
    {
        let fabric = InMemoryFabric()
        let carSide = HandsOneConnectionOverLate(fabric, to: "phone:10710")
        let car = VirtualEasyConnCar(pullCount: 1_000_000, reconnectable: true)
        car.start(env: RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: carSide))
        // 手机这头四条都接住了；车机那头，视频口的连接建好了，只是还没交到它手里。
        let phone = try await PhoneSide.bringUp(fabric)
        try await waitUntil("视频口的连接建好了、压在半路") { carSide.isHolding }

        await car.dropSession()
        for channel in [phone.c2p, phone.p2c, phone.ctrl] {
            try await expectClosedByCar(channel, "车机那头整个断了", silently: true)
        }
        carSide.handOver()
        try await expectClosedByCar(phone.media, "断掉之后才到车机手里的视频口", silently: true)

        let again = try await PhoneSide.bringUp(fabric)
        try await again.awaitPull()
        for channel in again.all { await channel.transport.close() }
    }

    /// 视频口没了、会话没拆的那一档：业务口照常应答（在 P2C 上请求录车麦，车机回执）；画面没收满就断了，车机
    /// 不凭空发那一组默认回传——真车机不会在画面的口没了的时候点一下屏、按一下键、报一次夜里（原来这条路照发，
    /// 经控制器的台子上意外重建画面的口时凭空多出一次「车机报了夜里」）。
    private func expectTheOtherChannelsUpAndNoRepliesOutOfNowhere(
        _ phone: PhoneSide, _ what: String, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        try await phone.p2c.transport.send(EasyConnFraming.business(EasyConnMicUplink.startCommand))
        let p2cReader = phone.p2c.reader
        let receipt = try await withTimeout("\(what)：车机回执", seconds: 10, file: file, line: line) {
            try await p2cReader.nextBusiness()
        }
        XCTAssertEqual(
            receipt?.command, EasyConnMicUplink.startReplyCommand, "\(what)：业务口照常应答", file: file, line: line)

        // 回执走了一个来回，要发的话早发出来了。把控制口、业务口第一条关掉，读到头：里面没有那一组回传。
        await phone.ctrl.transport.close()
        await phone.c2p.transport.close()
        var onCtrl: [UInt32] = []
        while let packet = try await phone.ctrl.reader.nextControl() { onCtrl.append(packet.command) }
        XCTAssertFalse(
            onCtrl.contains(EasyConnTouch.controlCommand), "\(what)：控制口上不该有默认的触控 / 按键：\(onCtrl)",
            file: file, line: line)
        var onC2P: [UInt32] = []
        while let packet = try await phone.c2p.reader.nextBusiness() { onC2P.append(packet.command) }
        XCTAssertFalse(
            onC2P.contains(EasyConnButton.command) || onC2P.contains(0x10200),
            "\(what)：业务口上不该有默认的实体键 / 昼夜：\(onC2P)", file: file, line: line)
    }

    // MARK: - 视频口静默超时

    /// 拉帧请求发出后一个字节都不回：差 1 毫秒到 10.08 秒时还没断，满了就关视频口——而且只关这一条。
    func testVideoSilencePastTheMeasuredLimitMakesTheCarCloseVideoOnly() async throws {
        let fabric = InMemoryFabric()
        let clock = VirtualClock()
        let car = VirtualEasyConnCar(pullCount: 1, videoSilenceTimeout: Self.measured)
        car.start(env: env(fabric, clock: clock))
        let phone = try await PhoneSide.bringUp(fabric)
        try await phone.awaitPull()
        XCTAssertEqual(clock.fixturePendingCount, 1, "计时在拉帧请求发出前就已挂上")
        XCTAssertEqual(clock.pendingCount, 0, "它是车机自己的定时器，不算在「被测代码挂着的」里")

        clock.advance(by: .milliseconds(10_079))
        XCTAssertEqual(clock.fixturePendingCount, 1, "差 1 毫秒到时限：计时器还挂着，没到点")
        clock.advance(by: .milliseconds(1))
        try await expectClosedByCar(phone.media, "视频口静默满 10.08 秒")

        // 没同时开「任一通道断即拆整条会话」：别的口照旧留着；画面没收满，车机不凭空发默认回传。
        try await expectTheOtherChannelsUpAndNoRepliesOutOfNowhere(phone, "视频口静默超时被车机关了")
    }

    /// 任何应答都重新计时，保活空帧也算：靠一帧空帧撑过两个「差 1 毫秒到时限」，之后会话还能正常收帧。
    func testAnEmptyKeepaliveFrameRestartsTheSilenceTimer() async throws {
        let fabric = InMemoryFabric()
        let clock = VirtualClock()
        let car = VirtualEasyConnCar(pullCount: 1, videoSilenceTimeout: Self.measured)
        car.start(env: env(fabric, clock: clock))
        let phone = try await PhoneSide.bringUp(fabric)
        try await phone.awaitPull()

        clock.advance(by: .milliseconds(10_079))
        try await phone.answerPull(with: Data())
        try await phone.awaitPull()  // 车机收到空帧后重新拉帧，计时重挂
        clock.advance(by: .milliseconds(10_079))  // 距第一次拉帧已 20.158 秒
        XCTAssertEqual(clock.fixturePendingCount, 1, "空帧之后重新计时：计时器还挂着，没到点")

        try await phone.answerPull(with: Self.frame)
        try await waitUntil("车机收到这一帧") { await car.recorder.videoCount() == 1 }
        XCTAssertEqual(clock.pendingCount, 0, "帧收满、不再拉帧，计时器已撤")
    }

    /// 两个开关一起开：视频口静默超时后整条会话都被拆。
    func testSilenceTimeoutWithTheTearDownSwitchEndsTheWholeSession() async throws {
        let fabric = InMemoryFabric()
        let clock = VirtualClock()
        let car = VirtualEasyConnCar(
            pullCount: 1, tearDownAllOnDrop: true, videoSilenceTimeout: Self.measured)
        car.start(env: env(fabric, clock: clock))
        let phone = try await PhoneSide.bringUp(fabric)
        try await phone.awaitPull()

        clock.advance(by: Self.measured)
        for channel in phone.all {
            try await expectClosedByCar(channel, "视频口静默超时", silently: true)
        }
    }

    // MARK: - 断开后的邀请只应答、不执行

    /// 会话还连着的时候再来一个邀请：车机照样应答 `{"status":true}`，但不反连，正在进行的会话不受影响。
    func testInviteDuringALiveSessionIsAnsweredButNotActedOn() async throws {
        let fabric = InMemoryFabric()
        let car = VirtualEasyConnCar(pullCount: 1, disconnectSettleTime: Self.settle)
        car.start(env: env(fabric))
        let phone = try await PhoneSide.bringUp(fabric)
        try await phone.awaitPull()

        try await expectInviteIgnored(fabric, by: car, "会话还连着")

        try await phone.answerPull(with: Self.frame)
        try await waitUntil("原来的会话照常收帧") { await car.recorder.videoCount() == 1 }
        let answered = await car.mirror.invitesAnswered
        XCTAssertEqual(answered, 2, "两个邀请都应答了")
    }

    /// 手机断开之后：差 1 毫秒到 100ms 时来的邀请仍然只应答、不反连；满 100ms 之后的邀请正常反连，
    /// 整套握手重新走通。
    func testInviteWithinTheSettleTimeAfterADisconnectIsIgnoredAndALaterOneWorks() async throws {
        let fabric = InMemoryFabric()
        let clock = VirtualClock()
        let car = VirtualEasyConnCar(pullCount: 1, disconnectSettleTime: Self.settle)
        car.start(env: env(fabric, clock: clock))
        let first = try await PhoneSide.bringUp(fabric)
        try await first.awaitPull()

        await first.hangUp()
        try await waitUntil("车机发现断开，开始计时") { clock.fixturePendingDelays == [Self.settle] }
        clock.advance(by: .milliseconds(99))
        try await expectInviteIgnored(fabric, by: car, "断开后 99ms")

        clock.advance(by: .milliseconds(1))
        let second = try await PhoneSide.bringUp(fabric)
        try await second.awaitPull()
        let answered = await car.mirror.invitesAnswered
        let ignored = await car.mirror.invitesIgnored
        XCTAssertEqual(answered, 3, "三个邀请都应答了")
        XCTAssertEqual(ignored, 1, "只有断开后 100ms 以内的那一个没执行")
    }

    /// 开了「只断了一部分连接时各有各的时刻」（`PartialDropTimes`）：业务口第二条断了，车机 300 毫秒之后收尾。数这
    /// 300 毫秒的也是车机自己的钟（不计数的那一种），不记在被测代码名下——用例等不到、打出钟上的现场时，
    /// 「被测代码挂着的定时器」里不该混着假车机的。
    func testTheTimerForAPartialDropIsTheCarsOwnToo() async throws {
        let fabric = InMemoryFabric()
        let clock = VirtualClock()
        let car = VirtualEasyConnCar(
            pullCount: 1, disconnectSettleTime: Self.settle, partialDropTimes: .measured)
        car.start(env: env(fabric, clock: clock))
        let phone = try await PhoneSide.bringUp(fabric)
        try await phone.awaitPull()

        await phone.p2c.transport.close()
        let wait = VirtualEasyConnCar.PartialDropTimes.measured.p2c
        try await waitUntil("车机发现业务口第二条断了，开始计时") { clock.fixturePendingDelays == [wait] }
        XCTAssertEqual(clock.pendingDelays, [], "这只钟是车机自己的")
        clock.advance(by: wait)
        for channel in [phone.c2p, phone.ctrl, phone.media] {
            try await expectClosedByCar(channel, "业务口第二条断了，满 300ms")
        }
    }

    /// 只断一条：车机不是立刻收尾，其余几条在这 100ms 里照常能用；满 100ms 才被关掉（不必另开
    /// `tearDownAllOnDrop`），车机同时回到空闲，能接下一次邀请（不必另开 `reconnectable`）。
    func testADropIsFollowedByTheSettleTimeBeforeTheCarClosesTheRestAndTakesTheNextInvite() async throws {
        let fabric = InMemoryFabric()
        let clock = VirtualClock()
        let car = VirtualEasyConnCar(pullCount: 1, disconnectSettleTime: Self.settle)
        car.start(env: env(fabric, clock: clock))
        let first = try await PhoneSide.bringUp(fabric)
        try await first.awaitPull()

        await first.media.transport.close()
        try await waitUntil("车机发现断开，开始计时") { clock.fixturePendingDelays == [Self.settle] }
        clock.advance(by: .milliseconds(99))
        // 差 1 毫秒：业务口还通着——请求录车麦，车机照常回执。
        try await first.p2c.transport.send(EasyConnFraming.business(EasyConnMicUplink.startCommand))
        let p2cReader = first.p2c.reader
        let receipt = try await withTimeout("收尾之前业务口照常应答", seconds: 10) {
            try await p2cReader.nextBusiness()
        }
        XCTAssertEqual(receipt?.command, EasyConnMicUplink.startReplyCommand)

        clock.advance(by: .milliseconds(1))
        for channel in [first.c2p, first.p2c, first.ctrl] {
            try await expectClosedByCar(channel, "手机断了 media，满 100ms")
        }
        let second = try await PhoneSide.bringUp(fabric)
        try await second.awaitPull()
        let ignored = await car.mirror.invitesIgnored
        XCTAssertEqual(ignored, 0)
    }

    /// 反连没建起来（手机没在听）也不能把车机卡在「忙」上：过 100ms 它回到空闲，下一次邀请正常走通。
    func testAFailedReverseConnectDoesNotLeaveTheCarBusyForever() async throws {
        let fabric = InMemoryFabric()
        let clock = VirtualClock()
        let car = VirtualEasyConnCar(pullCount: 1, disconnectSettleTime: Self.settle)
        car.start(env: env(fabric, clock: clock))

        try await PhoneSide.sendInvite(fabric)  // 手机没开监听口：车机反连不上
        try await waitUntil("车机放弃这次反连，开始计时") { clock.fixturePendingDelays == [Self.settle] }
        clock.advance(by: .milliseconds(99))
        try await expectInviteIgnored(fabric, by: car, "放弃反连后 99ms")
        clock.advance(by: .milliseconds(1))

        let phone = try await PhoneSide.bringUp(fabric)
        try await phone.awaitPull()
    }

    // MARK: - 声音焦点

    /// 手写的手机端在 P2C 上声明一路音乐并送数据包；包的第一个字节是编号。
    private func startAudio(on phone: PhoneSide) async throws {
        let config = EasyConnAudio.StartConfig(
            type: .music, sampleRate: 48000, channel: 2, format: EasyConnAudio.formatS16LE)
        try await phone.p2c.transport.send(
            EasyConnFraming.business(EasyConnAudio.startCommand, EasyConnAudio.encodeStart(config)))
    }

    private func sendAudio(_ index: UInt8, on phone: PhoneSide) async throws {
        try await phone.p2c.transport.send(
            EasyConnFraming.business(EasyConnAudio.dataCommand(for: .music), Data([index, 0, 0, 0])))
    }

    /// 等不到手机的应答算失败，不挂住。
    private func changeFocus(
        of car: VirtualEasyConnCar, _ change: EasyConnCarStatus.AudioFocusChange
    ) async throws {
        try await withTimeout("手机应答车机的声音焦点通知", seconds: 10) { await car.changeAudioFocus(change) }
    }

    private func playedIndices(_ car: VirtualEasyConnCar) async -> [UInt8] {
        await car.recorder.frames.compactMap { frame in
            if case .audio(let audio) = frame { return audio.payload.first }
            return nil
        }
    }

    /// 真接收端实测的规矩：永久失去焦点后播放器停掉，到来的数据全丢；焦点回来也不恢复，
    /// 要等新的 AudioStart 才重新出声。
    func testAfterAPermanentFocusLossTheCarPlaysNothingUntilANewAudioStart() async throws {
        let fabric = InMemoryFabric()
        let car = VirtualEasyConnCar(pullCount: 1)
        car.start(env: env(fabric))
        let phone = try await PhoneSide.bringUp(fabric)
        try await phone.awaitPull()
        // 手写的手机端要自己回车机状态通知，车机才会从 `changeAudioFocus` 返回。
        let c2p = phone.c2p
        let answering = Task {
            while let packet = try? await c2p.reader.nextBusiness() {
                try? await c2p.transport.send(EasyConnFraming.business(packet.command + 1))
            }
        }
        defer { answering.cancel() }

        try await startAudio(on: phone)
        try await sendAudio(0, on: phone)
        try await waitUntil("失去焦点之前的一包播了") { await car.recorder.audioCount() == 1 }

        try await changeFocus(of: car, .lostPermanently)
        try await sendAudio(1, on: phone)
        try await changeFocus(of: car, .gained)
        try await sendAudio(2, on: phone)
        try await waitUntil("失去焦点期间和焦点刚回来时的两包都被丢掉") {
            await car.mirror.audioPacketsDiscarded == 2
        }

        try await startAudio(on: phone)
        try await sendAudio(3, on: phone)
        try await waitUntil("重新声明之后的一包播了") { await car.recorder.audioCount() == 2 }
        let indices = await playedIndices(car)
        let starts = await car.mirror.audioStarts
        XCTAssertEqual(indices, [0, 3])
        XCTAssertEqual(starts, 2)
    }

    /// 短暂失去焦点：到来的数据丢掉，焦点回来后不用重新声明就恢复；被压低时照常播。
    func testATransientFocusLossMutesTheCarUntilTheFocusReturnsAndDuckingKeepsPlaying() async throws {
        let fabric = InMemoryFabric()
        let car = VirtualEasyConnCar(pullCount: 1)
        car.start(env: env(fabric))
        let phone = try await PhoneSide.bringUp(fabric)
        try await phone.awaitPull()
        let c2p = phone.c2p
        let answering = Task {
            while let packet = try? await c2p.reader.nextBusiness() {
                try? await c2p.transport.send(EasyConnFraming.business(packet.command + 1))
            }
        }
        defer { answering.cancel() }

        try await startAudio(on: phone)
        try await sendAudio(0, on: phone)
        try await waitUntil("失去焦点之前的一包播了") { await car.recorder.audioCount() == 1 }

        try await changeFocus(of: car, .lostTransiently)
        try await sendAudio(1, on: phone)
        try await waitUntil("短暂失去期间的一包被丢掉") { await car.mirror.audioPacketsDiscarded == 1 }
        try await changeFocus(of: car, .gained)
        try await sendAudio(2, on: phone)
        try await waitUntil("焦点回来后的一包播了") { await car.recorder.audioCount() == 2 }

        try await changeFocus(of: car, .ducked)
        try await sendAudio(3, on: phone)
        try await waitUntil("被压低期间的一包照常播了") { await car.recorder.audioCount() == 3 }
        let indices = await playedIndices(car)
        let starts = await car.mirror.audioStarts
        let discarded = await car.mirror.audioPacketsDiscarded
        XCTAssertEqual(indices, [0, 2, 3])
        XCTAssertEqual(starts, 1, "全程只声明过一次")
        XCTAssertEqual(discarded, 1)
    }
}

/// 虚拟车机的「司机切到别的界面 / 切回来」和 C2P 心跳，照真接收端实测的次序：
/// 退到后台先关视频口、再关控制口，业务口两条留着，约半秒后才报「已到后台」；回到前台先报「回到前台」，
/// 再连控制口（视频配置、心跳、启动重走一遍），控制口握手走完才连视频口，播放器重建、首帧重新校验。
/// 这里用手写的手机端核车机自己的行为。
final class VirtualEasyConnCarBackgroundTests: XCTestCase {
    private static let settle = VirtualEasyConnCar.measuredDisconnectSettleTime
    private static let delta = Data([0, 0, 0, 1, 0x41, 0x9A, 0x01])

    private struct Rig {
        let fabric = InMemoryFabric()
        let clock = VirtualClock()
        let car: VirtualEasyConnCar

        /// 车机照真车的规矩（任何一条连接被手机关了就拆整条会话、收尾等 100 毫秒），首帧校验开着。
        ///
        /// - Parameter tearsDown: 给 false 就是不拆会话的车机（旧行为：断了一条，其余几条原样留着）。
        init(
            heartbeatInterval: TimeSpan? = nil, videoSilenceTimeout: TimeSpan? = nil,
            mirrorRebuildDelay: TimeSpan? = nil, tearsDown: Bool = true
        ) {
            car = VirtualEasyConnCar(
                width: 1908, height: 672, pullCount: 1_000_000, enforceFirstFrameCheck: true,
                videoSilenceTimeout: videoSilenceTimeout,
                disconnectSettleTime: tearsDown ? VirtualEasyConnCarBackgroundTests.settle : nil,
                heartbeatInterval: heartbeatInterval, mirrorRebuildDelay: mirrorRebuildDelay)
            car.start(env: RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: fabric))
        }

        /// 手机重新在控制口、视频口上听着（握手时那两个监听口已经放掉了）。
        func listenForTheMirror() throws -> (ctrl: Arrivals, media: Arrivals) {
            (
                Arrivals(try fabric.listen(on: TransportEndpoint("phone:10711"))),
                Arrivals(try fabric.listen(on: TransportEndpoint("phone:10710")))
            )
        }
    }

    /// 一个监听口上连进来的连接：来一条记一条，用例既能等下一条，也能看「到现在来了几条」。
    private final class Arrivals: @unchecked Sendable {
        private let lock = NSLock()
        private var arrived: [any Transport] = []
        private var taken = 0
        let listener: any TransportListener

        init(_ listener: any TransportListener) {
            self.listener = listener
            Task {
                for await transport in listener.connections {
                    self.lock.withLock { self.arrived.append(transport) }
                }
            }
        }

        var count: Int { lock.withLock { arrived.count } }

        func next(_ what: String) async throws -> (transport: any Transport, reader: ChannelReader) {
            try await waitUntil(what, timeoutSeconds: 10) {
                self.lock.withLock { self.arrived.count > self.taken }
            }
            let transport = lock.withLock { () -> any Transport in
                defer { taken += 1 }
                return arrived[taken]
            }
            return (transport, ChannelReader(transport))
        }
    }

    /// 车机用的网络：它连手机视频口的那一下，手机那头已经接住了，车机这头要等放行才拿到这条连接。
    private final class HeldVideoPortFabric: TransportFabric {
        private let inner: InMemoryFabric
        private let released = OneShotSignal()

        init(_ inner: InMemoryFabric) { self.inner = inner }

        func release() { released.fire() }

        func listen(on endpoint: TransportEndpoint) throws -> any TransportListener {
            try inner.listen(on: endpoint)
        }

        func connect(to endpoint: TransportEndpoint) async throws -> any Transport {
            let transport = try await inner.connect(to: endpoint)
            if endpoint.id.hasSuffix(":10710") { _ = await released.wait() }
            return transport
        }
    }

    private func keyframe(_ width: Int, _ height: Int) -> Data {
        SyntheticH264.keyframe(displayWidth: width, displayHeight: height)
    }

    /// 读 C2P 上车机发来的下一条。
    private func nextOnC2P(_ phone: PhoneSide, _ what: String) async throws -> EasyConnFraming.Packet {
        let reader = phone.c2p.reader
        let packet = try await withTimeout(what, seconds: 10) { try await reader.nextBusiness() }
        return try XCTUnwrap(packet, what)
    }

    private func reply(to packet: EasyConnFraming.Packet, on phone: PhoneSide) async throws {
        try await phone.c2p.transport.send(EasyConnFraming.business(packet.command + 1, extra: packet.extra))
    }

    private func sendAudio(_ index: UInt8, on phone: PhoneSide, declaring: Bool = false) async throws {
        if declaring {
            let config = EasyConnAudio.StartConfig(
                type: .music, sampleRate: 48000, channel: 2, format: EasyConnAudio.formatS16LE)
            try await phone.p2c.transport.send(
                EasyConnFraming.business(EasyConnAudio.startCommand, EasyConnAudio.encodeStart(config)))
        }
        try await phone.p2c.transport.send(
            EasyConnFraming.business(EasyConnAudio.dataCommand(for: .music), Data([index, 0, 0, 0])))
    }

    /// 车机回到前台时手机这头照规矩把控制口握手答完，返回新的两条连接。`beforeTheVideoPort` 在答
    /// 「启动」之前调：那时车机还不该来连视频口。
    private func answerTheReturningMirror(
        _ mirror: (ctrl: Arrivals, media: Arrivals), replying size: (width: Int, height: Int),
        beforeTheVideoPort: () async throws -> Void = {}
    ) async throws -> (
        requested: EasyConnCapture.Config, ctrl: (transport: any Transport, reader: ChannelReader),
        media: (transport: any Transport, reader: ChannelReader)
    ) {
        let ctrl = try await mirror.ctrl.next("车机重新连控制口")
        let config = try await withTimeout("车机重新发视频配置", seconds: 10) { try await ctrl.reader.nextControl() }
        XCTAssertEqual(config?.command, 0x10)
        let requested = try EasyConnCapture.parse(try XCTUnwrap(config).body)
        let body =
            EasyConnFraming.le(0) + EasyConnFraming.le(UInt32(size.width), 2)
            + EasyConnFraming.le(UInt32(size.height), 2)
        try await ctrl.transport.send(EasyConnFraming.control(0x11, body))
        let beat = try await withTimeout("车机发心跳", seconds: 10) { try await ctrl.reader.nextControl() }
        XCTAssertEqual(beat?.command, 0x40)
        try await ctrl.transport.send(EasyConnFraming.control(0x41))
        let start = try await withTimeout("车机发启动", seconds: 10) { try await ctrl.reader.nextControl() }
        XCTAssertEqual(start?.command, 0x70)
        try await beforeTheVideoPort()
        try await ctrl.transport.send(EasyConnFraming.control(0x71))
        let media = try await mirror.media.next("车机重新连视频口")
        return (requested, ctrl, media)
    }

    private func awaitPull(on media: (transport: any Transport, reader: ChannelReader)) async throws {
        let reader = media.reader
        let pull = try await withTimeout("等车机的拉帧请求", seconds: 10) { try await reader.nextControl() }
        XCTAssertEqual(pull?.command, 0x72)
    }

    // MARK: - 切到别的界面

    /// 切走：视频口、控制口被车机关掉；业务口两条不动；500 毫秒后（差 1 毫秒不发）才在 C2P 上报
    /// 「已到后台」。车机自己关的这两条不算手机掉线——照真车规矩的「断一条拆整条」不触发。
    func testLeavingClosesTheMirrorKeepsTheBusinessChannelsAndAnnouncesHalfASecondLater() async throws {
        let rig = Rig()
        let phone = try await PhoneSide.bringUp(rig.fabric)
        try await phone.awaitPull()
        try await phone.answerPull(with: keyframe(1904, 672))
        try await phone.awaitPull()
        try await sendAudio(0, on: phone, declaring: true)
        let car = rig.car
        try await waitUntil("切走之前的一帧和一包声音到了") {
            let (video, audio) = await (car.recorder.videoCount(), car.recorder.audioCount())
            return video == 1 && audio == 1
        }

        await car.goToBackground()
        try await expectClosedByCar(phone.media, "车机退到后台")
        try await expectClosedByCar(phone.ctrl, "车机退到后台")
        XCTAssertEqual(
            rig.clock.pendingDelays, [.milliseconds(500)], "时钟上只挂着那条通知：没有「发现断开后收尾」的计时")

        rig.clock.advance(by: .milliseconds(499))
        XCTAssertEqual(rig.clock.pendingDelays, [.milliseconds(1)], "差 1 毫秒：通知还没发")
        let before = await car.unansweredC2P()
        XCTAssertEqual(before, [])
        rig.clock.advance(by: .milliseconds(1))
        let notice = try await nextOnC2P(phone, "车机报已到后台")
        XCTAssertEqual(notice.command, EasyConnCarStatus.command)
        XCTAssertEqual(EasyConnCarStatus.runStatus(in: notice.body), .background)
        try await reply(to: notice, on: phone)
        try await waitUntil("车机收到了应答") { await car.unansweredC2P().isEmpty }

        // 过了「发现断开后收尾」的那段时间，业务口照常：声音照收。
        rig.clock.advance(by: Self.settle)
        try await sendAudio(1, on: phone)
        try await waitUntil("后台期间的声音到了") { await car.recorder.audioCount() == 2 }
        let (ended, unsolicited) = await (car.mirror.c2pEnded, car.mirror.unsolicitedC2P)
        XCTAssertFalse(ended, "业务口没有被车机关")
        XCTAssertEqual(unsolicited, [])
    }

    /// 通知多久之后发是可调的：给 0 就当场发（等手机应答了才返回）；给 nil 就一直不发——那不是
    /// 退到后台，是这两条口真的断了。
    func testTheAnnouncementCanBeImmediateOrNeverCome() async throws {
        let immediate = Rig()
        let phone = try await PhoneSide.bringUp(immediate.fabric)
        try await phone.awaitPull()
        let car = immediate.car
        let leaving = Task { await car.goToBackground(announceAfter: TimeSpan(nanos: 0)) }
        let notice = try await nextOnC2P(phone, "不拨钟通知也到了")
        XCTAssertEqual(EasyConnCarStatus.runStatus(in: notice.body), .background)
        XCTAssertEqual(immediate.clock.pendingCount, 0)
        try await reply(to: notice, on: phone)
        try await withTimeout("手机应答之后才返回", seconds: 10) { await leaving.value }

        let never = Rig()
        let other = try await PhoneSide.bringUp(never.fabric)
        try await other.awaitPull()
        await never.car.goToBackground(announceAfter: nil)
        try await expectClosedByCar(other.media, "车机关了视频口")
        try await expectClosedByCar(other.ctrl, "车机关了控制口")
        XCTAssertEqual(never.clock.pendingCount, 0, "没有排通知")
        never.clock.advance(by: .seconds(60))
        let sent = await never.car.unansweredC2P()
        XCTAssertEqual(sent, [], "过多久都没发过通知")
    }

    /// 手机这头四条都接住、握手算走完的时候，车机那头接视频口的那一步可能还没轮到跑。这时退到后台，
    /// 车机等那两条口连完再关——不能什么都没关到、随后那两条口照常连上，把「退到后台」丢了。
    func testLeavingWhileTheMirrorIsStillComingUpClosesItOnceItIsUp() async throws {
        let fabric = InMemoryFabric()
        let held = HeldVideoPortFabric(fabric)
        let clock = VirtualClock()
        let car = VirtualEasyConnCar(
            width: 1908, height: 672, pullCount: 1_000_000, enforceFirstFrameCheck: true,
            disconnectSettleTime: Self.settle)
        car.start(env: RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: held))
        // 手机这头握手走完了；车机连视频口的那一下还没返回。
        let phone = try await PhoneSide.bringUp(fabric)

        let left = OneShotSignal()
        Task {
            await car.goToBackground(announceAfter: nil)
            left.fire()
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(left.isFired, "那两条口还没连完：还没关，也还没返回")

        held.release()
        try await expectClosedByCar(phone.media, "连完之后车机关了视频口")
        try await expectClosedByCar(phone.ctrl, "连完之后车机关了控制口")
        let returned = try await withTimeout("关掉之后返回", seconds: 10) { await left.wait() }
        XCTAssertTrue(returned)
        let ended = await car.mirror.c2pEnded
        XCTAssertFalse(ended, "业务口照常")
    }

    /// 同一个时刻车机改屏区尺寸：等那两条口连完再在控制口上发视频配置——不能什么都没发就返回，
    /// 那样手机一直不知道尺寸变了（用例看到「在出画面了」就改尺寸时，一直等不到手机跟着换）。
    func testResizingWhileTheMirrorIsStillComingUpAsksOnceItIsUp() async throws {
        let fabric = InMemoryFabric()
        let held = HeldVideoPortFabric(fabric)
        let car = VirtualEasyConnCar(
            width: 1908, height: 672, pullCount: 1_000_000, enforceFirstFrameCheck: true,
            disconnectSettleTime: Self.settle)
        car.start(env: RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: held))
        // 手机这头握手走完了；车机连视频口的那一下还没返回。
        let phone = try await PhoneSide.bringUp(fabric)

        let answered = OneShotSignal()
        let asking = Task { () -> Int? in
            let replied = await car.reconfigure(width: 2348, height: 816)
            answered.fire()
            return replied?.width
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(answered.isFired, "那两条口还没连完：还没发，也还没返回")

        held.release()
        let ctrl = phone.ctrl
        let asked = try await withTimeout("连完之后车机在控制口上发了视频配置", seconds: 10) {
            try await ctrl.reader.nextControl()
        }
        XCTAssertEqual(asked?.command, 0x10)
        let wanted = try EasyConnCapture.parse(try XCTUnwrap(asked).body)
        XCTAssertEqual([wanted.width, wanted.height], [2348, 816])
        let body = EasyConnFraming.le(0) + EasyConnFraming.le(2336, 2) + EasyConnFraming.le(816, 2)
        try await ctrl.transport.send(EasyConnFraming.control(0x11, body))
        let width = try await withTimeout("手机应答之后返回应答的尺寸", seconds: 10) { await asking.value }
        XCTAssertEqual(width, 2336)
    }

    // MARK: - 切回来

    /// 切回来：先在 C2P 上报「回到前台」，手机应答了才连控制口；视频配置按车机**此刻**的屏区重发，
    /// 心跳、启动重走；控制口握手走完才连视频口；播放器是新建的，首帧重新校验——先到的增量帧被拒，
    /// 尺寸对得上的关键帧才上屏，布局按这次的应答来。
    func testComingBackAnnouncesThenReconnectsControlThenVideoAndChecksTheFirstFrameAgain() async throws {
        let rig = Rig()
        let phone = try await PhoneSide.bringUp(rig.fabric)
        try await phone.awaitPull()
        try await phone.answerPull(with: keyframe(1904, 672))
        let car = rig.car
        try await waitUntil("切走之前的一帧到了") { await car.recorder.videoCount() == 1 }
        await car.goToBackground(announceAfter: nil)

        let mirror = try rig.listenForTheMirror()
        // 司机在别的界面时顺手换了一档布局：回来时要的是新尺寸。
        car.setRequestedSize(width: 1280, height: 720)
        let returning = Task { await car.returnToForeground() }
        let notice = try await nextOnC2P(phone, "车机报回到前台")
        XCTAssertEqual(notice.command, EasyConnCarStatus.command)
        XCTAssertEqual(EasyConnCarStatus.runStatus(in: notice.body), .foreground)
        // 手机还没应答这条通知：车机不该已经来连了（给它 50 毫秒真实时间犯错）。
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(mirror.ctrl.count, 0, "通知的应答没到，车机不连控制口")
        try await reply(to: notice, on: phone)

        let back = try await answerTheReturningMirror(mirror, replying: (1280, 720)) {
            try await Task.sleep(nanoseconds: 50_000_000)
            XCTAssertEqual(mirror.media.count, 0, "控制口握手没走完，车机不连视频口")
        }
        XCTAssertEqual(back.requested.width, 1280)
        XCTAssertEqual(back.requested.height, 720)
        try await withTimeout("两条口都连回来之后才返回", seconds: 10) { await returning.value }

        // 新的播放器：先来一个增量帧——被首帧校验拒掉；旧尺寸的关键帧——也拒；新尺寸的关键帧才上屏。
        try await awaitPull(on: back.media)
        try await back.media.transport.send(EasyConnFraming.pullFrame(Self.delta))
        try await awaitPull(on: back.media)
        try await back.media.transport.send(EasyConnFraming.pullFrame(keyframe(1904, 672)))
        try await awaitPull(on: back.media)
        try await back.media.transport.send(EasyConnFraming.pullFrame(keyframe(1280, 720)))
        try await waitUntil("新尺寸的关键帧上屏") { await car.recorder.videoCount() == 2 }
        let (timeline, rejected, replied, view) = await (
            car.mirror.videoTimeline, car.mirror.rejectedFrames, car.mirror.repliedSize, car.mirror.viewSize
        )
        XCTAssertEqual(
            timeline,
            ["应答 1904×672", "关键帧 1904×672", "应答 1280×720", "帧", "关键帧 1904×672", "关键帧 1280×720"])
        XCTAssertEqual(rejected, 2, "回来之后首帧校验重新做了")
        XCTAssertEqual(replied?.width, 1280)
        XCTAssertEqual(view?.width, 1280, "布局按这次的应答摆")
        XCTAssertEqual(rig.clock.pendingCount, 0, "整个来回车机没有当成断开")

        // 新的控制口上触控照常：车机按新布局发。
        await car.touchDown(viewX: 640, viewY: 360)
        let ctrlReader = back.ctrl.reader
        let touch = try await withTimeout("新控制口上的触控", seconds: 10) { try await ctrlReader.nextControl() }
        XCTAssertEqual(touch?.command, EasyConnTouch.controlCommand)
    }

    /// 时间线上看到一帧的时候，它的首帧校验已经做完、拒了的那一笔也已经记了：两样是同一步记的。用例等到
    /// 「时间线上有这一帧」就接着读拒了几帧、或者让车机换尺寸，不用再多等一句。
    ///
    /// 改之前先记时间线、后核：用例看到这一帧就往下走，核的那一步还没轮到。
    func testAFrameOnTheTimelineHasAlreadyBeenThroughTheFirstFrameCheck() async throws {
        let rig = Rig()
        let phone = try await PhoneSide.bringUp(rig.fabric)
        let car = rig.car
        // 头一帧是增量帧（没有参数集）：拒；再来一个尺寸不对的关键帧：也拒。
        for (round, frame) in [Self.delta, keyframe(1280, 720)].enumerated() {
            try await phone.awaitPull()
            try await phone.answerPull(with: frame)
            try await waitUntil("第 \(round + 1) 帧上了时间线") {
                await car.mirror.videoTimeline.count == round + 2
            }
            let rejected = await car.mirror.rejectedFrames
            XCTAssertEqual(rejected, round + 1, "时间线上看到它的时候，拒的这一笔已经记了")
        }
        let (timeline, shown) = await (car.mirror.videoTimeline, car.recorder.videoCount())
        XCTAssertEqual(timeline, ["应答 1904×672", "帧", "关键帧 1280×720"], "拒掉的帧照样在时间线上")
        XCTAssertEqual(shown, 0)
    }

    /// 旧的那条视频连接上读到的一帧还没处置，车机就切走、换了一档布局回来了：那一帧属于已经不在的播放器，
    /// 不拿回来之后才应答的新尺寸去核它——不记拒绝、不上时间线、不上屏。真车机每条视频连接有自己的播放器；
    /// 这里读帧的任务和重新打开画面的任务是两个，平时碰不到一起，用 `holdFrames` 把读到的帧按住来摆。
    ///
    /// 改之前：按住的那一帧放开之后被拿去和新尺寸（1280×720）比，旧尺寸的关键帧记成一次拒绝——经编排器的
    /// 用例里「首帧校验一帧不拒」偶尔红在这上面。
    func testAFrameReadBeforeTheMirrorWasReopenedIsNotCheckedAgainstTheNewSize() async throws {
        let rig = Rig()
        let phone = try await PhoneSide.bringUp(rig.fabric)
        let car = rig.car
        let (read, released) = (OneShotSignal(), OneShotSignal())
        car.holdFrames {
            read.fire()
            await released.wait()
        }
        try await phone.awaitPull()
        try await phone.answerPull(with: keyframe(1904, 672))
        let wasRead = try await withTimeout("车机读到了那一帧，还没处置", seconds: 10) { await read.wait() }
        XCTAssertTrue(wasRead)
        // 之后的帧不按。
        car.holdFrames(until: nil)

        // 切走，换一档布局回来。
        await car.goToBackground(announceAfter: nil)
        let mirror = try rig.listenForTheMirror()
        car.setRequestedSize(width: 1280, height: 720)
        let returning = Task { await car.returnToForeground() }
        let notice = try await nextOnC2P(phone, "车机报回到前台")
        try await reply(to: notice, on: phone)
        let back = try await answerTheReturningMirror(mirror, replying: (1280, 720))
        try await withTimeout("两条口都连回来之后才返回", seconds: 10) { await returning.value }

        // 放开那一帧，给它 50 毫秒真实时间犯错；再在新连接上给一个新尺寸的关键帧，等它上屏。
        released.fire()
        try await Task.sleep(nanoseconds: 50_000_000)
        try await awaitPull(on: back.media)
        try await back.media.transport.send(EasyConnFraming.pullFrame(keyframe(1280, 720)))
        try await waitUntil("新尺寸的关键帧上屏") { await car.recorder.videoCount() == 1 }
        let (timeline, rejected, view) = await (
            car.mirror.videoTimeline, car.mirror.rejectedFrames, car.mirror.viewSize
        )
        XCTAssertEqual(rejected, 0, "旧连接上读到的那一帧没有被拿去和新尺寸比")
        XCTAssertEqual(timeline, ["应答 1904×672", "应答 1280×720", "关键帧 1280×720"])
        XCTAssertEqual(view?.width, 1280, "布局是这次回来的，没被那一帧动过")
    }

    /// 车机屏上的一下发没发出去，车机说得出来：还没有会话、投屏应用在后台（控制口关着）是「没发出去」，连着的
    /// 时候是「发了」。用例拿它分清「点了、手机没收到」和「根本没点出去」，不用等手机那头超时。
    func testATouchSaysWhetherItWentOut() async throws {
        let rig = Rig()
        let car = rig.car
        let early = await car.touchDown(viewX: 640, viewY: 360)
        XCTAssertFalse(early, "还没有会话：没发出去")

        let phone = try await PhoneSide.bringUp(rig.fabric)
        try await phone.awaitPull()
        let connected = await car.touch(.down, viewX: 640, viewY: 360)
        XCTAssertTrue(connected, "会话连着：发了")
        let ctrlReader = phone.ctrl.reader
        let touch = try await withTimeout("控制口上的那一下", seconds: 10) { try await ctrlReader.nextControl() }
        XCTAssertEqual(touch?.command, EasyConnTouch.controlCommand)

        await car.goToBackground(announceAfter: nil)
        let away = await car.touch(.up, viewX: 640, viewY: 360)
        XCTAssertFalse(away, "投屏应用在后台、控制口关着：没发出去")
    }

    /// 只报「回到前台」而不连口（给用例看手机等不到时怎么办）：通知照发，控制口上没有连接来。
    func testComingBackWithoutReconnectingOnlyAnnounces() async throws {
        let rig = Rig()
        let phone = try await PhoneSide.bringUp(rig.fabric)
        try await phone.awaitPull()
        await rig.car.goToBackground(announceAfter: nil)
        let mirror = try rig.listenForTheMirror()
        let car = rig.car
        let returning = Task { await car.returnToForeground(reconnecting: false) }
        let notice = try await nextOnC2P(phone, "车机报回到前台")
        XCTAssertEqual(EasyConnCarStatus.runStatus(in: notice.body), .foreground)
        try await reply(to: notice, on: phone)
        try await withTimeout("应答之后就返回", seconds: 10) { await returning.value }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(mirror.ctrl.count + mirror.media.count, 0)
    }

    // MARK: - 邀请把车机应用拉回前台

    /// 司机在别的界面时手机发来邀请：真接收端上，邀请会把投屏应用拉回前台。会话还连着，所以邀请
    /// 只应答不执行；但应用回到了前台——记一次，并且和司机自己回来一样报「回到前台」、把两条口连回来。
    /// 司机就在投屏页面时来的邀请不算。
    func testAnInviteWhileTheDriverIsOnAnotherScreenPullsTheAppBack() async throws {
        let rig = Rig()
        let phone = try await PhoneSide.bringUp(rig.fabric)
        try await phone.awaitPull()
        let car = rig.car

        // 对照：司机在投屏页面，会话连着，来一个邀请——只应答，不算拉回。
        try await PhoneSide.sendInvite(rig.fabric)
        try await waitUntil("邀请被应答、没有执行") { await car.mirror.invitesIgnored == 1 }
        let none = await car.mirror.foregroundHijacks
        XCTAssertEqual(none, 0)

        await car.goToBackground(announceAfter: nil)
        let mirror = try rig.listenForTheMirror()
        try await PhoneSide.sendInvite(rig.fabric)
        try await waitUntil("车机应用被拉回前台") { await car.mirror.foregroundHijacks == 1 }
        let notice = try await nextOnC2P(phone, "被拉回前台后车机报回到前台")
        XCTAssertEqual(EasyConnCarStatus.runStatus(in: notice.body), .foreground)
        try await reply(to: notice, on: phone)
        let back = try await answerTheReturningMirror(mirror, replying: (1904, 672))
        XCTAssertEqual(back.requested.width, 1908)
        try await awaitPull(on: back.media)
        let (answered, ignored) = await (car.mirror.invitesAnswered, car.mirror.invitesIgnored)
        XCTAssertEqual(answered, 3, "握手的那一个加后来的两个，都应答了")
        XCTAssertEqual(ignored, 2, "会话连着，后来的两个都没有执行")

        // 已经回到前台了：再来一个邀请不再算。
        try await PhoneSide.sendInvite(rig.fabric)
        try await waitUntil("邀请被应答、没有执行") { await car.mirror.invitesIgnored == 3 }
        let hijacks = await car.mirror.foregroundHijacks
        XCTAssertEqual(hijacks, 1)
    }

    /// 司机在别的界面时会话整个断了，手机再发邀请重连：这个邀请车机会执行，同样把应用拉回前台、记一次。
    func testAnInviteAfterTheSessionDroppedAlsoPullsTheAppBack() async throws {
        let rig = Rig()
        let first = try await PhoneSide.bringUp(rig.fabric)
        try await first.awaitPull()
        let car = rig.car
        await car.goToBackground(announceAfter: nil)
        await first.hangUp()
        let clock = rig.clock
        try await waitUntil("车机发现断开，开始计时") { clock.fixturePendingDelays == [Self.settle] }
        clock.advance(by: Self.settle)

        let second = try await PhoneSide.bringUp(rig.fabric)
        try await second.awaitPull()
        let hijacks = await car.mirror.foregroundHijacks
        XCTAssertEqual(hijacks, 1, "重连的邀请把司机从别的界面拉了回来")
    }

    // MARK: - C2P 心跳

    /// 开了心跳：每 3 秒在 C2P 上发一个 `0x70000000`，到点就记「该发的」加一，手机回了才记「应答了的」；
    /// 节拍不漂移（一次拨过去 7 秒，中间到点的两拍都发）；车机在后台照发；这条连接断了就停。
    func testHeartbeatsGoOutEveryThreeSecondsAlsoInTheBackgroundAndStopWithTheSession() async throws {
        let rig = Rig(heartbeatInterval: VirtualEasyConnCar.measuredHeartbeatInterval)
        let phone = try await PhoneSide.bringUp(rig.fabric)
        try await phone.awaitPull()
        let car = rig.car
        XCTAssertEqual(rig.clock.fixturePendingDelays, [.seconds(3)])
        XCTAssertEqual(rig.clock.pendingDelays, [], "心跳是车机自己的定时器，不算在「被测代码挂着的」里")
        XCTAssertEqual(car.heartbeatsDue, 0)

        rig.clock.advance(by: .milliseconds(2999))
        XCTAssertEqual(car.heartbeatsDue, 0, "差 1 毫秒：还没到点")
        rig.clock.advance(by: .milliseconds(1))
        XCTAssertEqual(car.heartbeatsDue, 1, "到点当场记数")
        let first = try await nextOnC2P(phone, "第一个心跳")
        XCTAssertEqual(first.command, 0x7000_0000)
        let unanswered = await car.mirror.heartbeatsAnswered
        XCTAssertEqual(unanswered, 0, "手机还没回")
        try await phone.c2p.transport.send(EasyConnFraming.business(0x7000_0001))
        try await waitUntil("第一个心跳被应答") { await car.mirror.heartbeatsAnswered == 1 }

        // 一次拨 7 秒（到第 10 秒）：第 6、9 秒的两拍都到点。
        rig.clock.advance(by: .seconds(7))
        XCTAssertEqual(car.heartbeatsDue, 3)
        XCTAssertEqual(rig.clock.fixturePendingDelays, [.seconds(2)], "下一拍在第 12 秒，不因为这次拨得久而推迟")
        for index in 2...3 {
            let beat = try await nextOnC2P(phone, "第 \(index) 个心跳")
            XCTAssertEqual(beat.command, 0x7000_0000)
            try await phone.c2p.transport.send(EasyConnFraming.business(0x7000_0001))
        }
        try await waitUntil("三个心跳都被应答") { await car.mirror.heartbeatsAnswered == 3 }

        // 车机在后台：心跳照发。
        await car.goToBackground(announceAfter: nil)
        rig.clock.advance(by: .seconds(2))
        XCTAssertEqual(car.heartbeatsDue, 4)
        let background = try await nextOnC2P(phone, "后台期间的心跳")
        XCTAssertEqual(background.command, 0x7000_0000)
        try await phone.c2p.transport.send(EasyConnFraming.business(0x7000_0001))
        try await waitUntil("后台期间的心跳被应答") { await car.mirror.heartbeatsAnswered == 4 }

        // 手机关了 C2P：心跳停掉，时钟上只剩车机「发现断开后收尾」的那一个计时。
        await phone.c2p.transport.close()
        // 「读到头」记下之后，车机才撤心跳的计时、挂上收尾的那一个：等到时钟上只剩它，不当场看。
        let clock = rig.clock
        try await waitUntil("车机把 C2P 读到头，时钟上只剩收尾的计时") {
            await car.mirror.c2pEnded && clock.fixturePendingDelays == [Self.settle]
        }
        rig.clock.advance(by: .seconds(30))
        XCTAssertEqual(car.heartbeatsDue, 4, "会话没了之后不再有心跳到点")
        let unsolicited = await car.mirror.unsolicitedC2P
        XCTAssertEqual(unsolicited, [], "心跳的应答都对上了账")
    }

    /// 默认不发心跳（旧行为）：时钟上什么都不挂。
    func testWithoutTheSwitchNoHeartbeatIsSent() async throws {
        let rig = Rig()
        let phone = try await PhoneSide.bringUp(rig.fabric)
        try await phone.awaitPull()
        XCTAssertEqual(rig.clock.pendingCount, 0)
        rig.clock.advance(by: .seconds(60))
        XCTAssertEqual(rig.car.heartbeatsDue, 0)
        let sent = await rig.car.unansweredC2P()
        XCTAssertEqual(sent, [])
    }

    // MARK: - 画面的口被手机关了：只重建画面

    /// 手机在握手的 `0x10011` 里要了「画面的口断了只重建画面」。
    private static let asksForRebuild = Data(#"{"phoneType":"iOS","mirrorRequestReconnect":true}"#.utf8)
    private static let rebuildDelay = VirtualEasyConnCar.measuredMirrorRebuildDelay

    /// 连上（手机要了只重建画面），车机显示一帧、收到一包声音，接着在等下一帧。
    private func bringUpAskingForRebuild(_ rig: Rig, asking: Bool = true) async throws -> PhoneSide {
        let phone = try await PhoneSide.bringUp(rig.fabric, phoneInfo: asking ? Self.asksForRebuild : Data())
        try await phone.awaitPull()
        try await phone.answerPull(with: keyframe(1904, 672))
        try await phone.awaitPull()
        try await sendAudio(0, on: phone, declaring: true)
        let car = rig.car
        try await waitUntil("一帧画面和一包声音到了") {
            let (video, audio) = await (car.recorder.videoCount(), car.recorder.audioCount())
            return video == 1 && audio == 1
        }
        return phone
    }

    /// 手机关了视频口：认这个键的车机不拆会话——把控制口也放下，660 毫秒后（差 1 毫秒不连）自己重新连
    /// 控制口（视频配置、心跳、启动重走）和视频口，接着拉帧；播放器是新建的，首帧重新校验。业务口两条
    /// 自始至终不动，声音照收。时钟上没有「发现断开后收尾」的那个计时。
    func testAnAskedCarRebuildsOnlyTheMirrorWhenThePhoneClosesTheVideoPort() async throws {
        let rig = Rig(mirrorRebuildDelay: Self.rebuildDelay)
        let phone = try await bringUpAskingForRebuild(rig)
        let car = rig.car
        let mirror = try rig.listenForTheMirror()

        await phone.media.transport.close()
        try await expectClosedByCar(phone.ctrl, "视频口被手机关了，车机把控制口也放下")
        XCTAssertEqual(rig.clock.pendingDelays, [Self.rebuildDelay], "只挂着重新连的计时，没有收尾的计时")
        rig.clock.advance(by: .milliseconds(659))
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(mirror.ctrl.count, 0, "差 1 毫秒：还没来连")
        rig.clock.advance(by: .milliseconds(1))

        let back = try await answerTheReturningMirror(mirror, replying: (1904, 672))
        XCTAssertEqual(back.requested.width, 1908)
        XCTAssertEqual(back.requested.height, 672)
        try await awaitPull(on: back.media)
        // 新建的播放器：增量帧过不了首帧校验，关键帧才上屏。
        try await back.media.transport.send(EasyConnFraming.pullFrame(Self.delta))
        try await awaitPull(on: back.media)
        try await back.media.transport.send(EasyConnFraming.pullFrame(keyframe(1904, 672)))
        try await waitUntil("重建之后的关键帧上屏") { await car.recorder.videoCount() == 2 }
        try await sendAudio(1, on: phone)
        try await waitUntil("声音照收") { await car.recorder.audioCount() == 2 }
        let (ended, rebuilds, rejected, starts) = await (
            car.mirror.c2pEnded, car.mirror.mirrorRebuilds, car.mirror.rejectedFrames, car.mirror.audioStarts
        )
        XCTAssertFalse(ended, "业务口没有被车机关")
        XCTAssertEqual(rebuilds, 1)
        XCTAssertEqual(rejected, 1, "首帧重新校验：先到的增量帧被拒")
        XCTAssertEqual(starts, 1)
        XCTAssertEqual(mirror.ctrl.count, 1, "只连回来一次")
    }

    /// 手机关的是控制口：一样，车机把视频口也放下，660 毫秒后两条口重新连。
    func testClosingTheControlPortRebuildsTheMirrorTheSameWay() async throws {
        let rig = Rig(mirrorRebuildDelay: Self.rebuildDelay)
        let phone = try await bringUpAskingForRebuild(rig)
        let mirror = try rig.listenForTheMirror()

        await phone.ctrl.transport.close()
        try await expectClosedByCar(phone.media, "控制口被手机关了，车机把视频口也放下")
        XCTAssertEqual(rig.clock.pendingDelays, [Self.rebuildDelay])
        rig.clock.advance(by: Self.rebuildDelay)
        let back = try await answerTheReturningMirror(mirror, replying: (1904, 672))
        try await awaitPull(on: back.media)
        let (ended, rebuilds) = await (rig.car.mirror.c2pEnded, rig.car.mirror.mirrorRebuilds)
        XCTAssertFalse(ended)
        XCTAssertEqual(rebuilds, 1)
    }

    /// 手机没要（握手里没带那个键），或者这台车机不认它：照旧——发现断开后等 100 毫秒，拆整条会话。
    func testWithoutTheKeyOrOnACarThatDoesNotKnowItTheSessionIsTornDownAsBefore() async throws {
        for (what, honours, asking) in [("手机没要", true, false), ("车机不认", false, true)] {
            let rig = Rig(mirrorRebuildDelay: honours ? Self.rebuildDelay : nil)
            let phone = try await bringUpAskingForRebuild(rig, asking: asking)
            let clock = rig.clock
            // 收尾的那只钟是车机自己的（不计数的那一种）：关口之前它的钟上没有这个时长的。
            XCTAssertFalse(clock.fixturePendingDelays.contains(Self.settle), "\(what)：前提——关口之前没有收尾的计时")
            await phone.media.transport.close()
            try await waitUntil("\(what)：车机开始收尾的计时") {
                clock.fixturePendingDelays.contains(Self.settle)
            }
            clock.advance(by: Self.settle)
            try await expectClosedByCar(phone.c2p, "\(what)：整条会话被拆")
            try await expectClosedByCar(phone.ctrl, "\(what)：整条会话被拆")
            let rebuilds = await rig.car.mirror.mirrorRebuilds
            XCTAssertEqual(rebuilds, 0, what)
        }
    }

    /// 到点去连的时候手机不在听：隔 300 毫秒再试，业务口还连着就一直试；手机听上了，下一次就连上。
    func testWhileThePhoneIsNotListeningTheCarKeepsTryingEvery300Milliseconds() async throws {
        let rig = Rig(mirrorRebuildDelay: Self.rebuildDelay)
        let phone = try await bringUpAskingForRebuild(rig)
        let clock = rig.clock
        let retry = VirtualEasyConnCar.measuredMirrorRebuildRetry
        XCTAssertEqual(retry, .milliseconds(300))

        await phone.media.transport.close()
        try await expectClosedByCar(phone.ctrl, "车机把控制口也放下")
        // 每一轮等的是「这一次没连上之后新挂上的」那只闹钟：拨钟之前记下挂过几只，涨了才算——三只闹钟是
        // 同一个时长，只看时长分不出是不是新的。
        var timers = clock.scheduledCount
        clock.advance(by: Self.rebuildDelay)
        for attempt in 1...3 {
            let before = timers
            try await waitUntil("第 \(attempt) 次没连上，排了下一次") {
                clock.scheduledCount > before && clock.pendingDelays == [retry]
            }
            timers = clock.scheduledCount
            if attempt < 3 { clock.advance(by: retry) }
        }
        let mirror = try rig.listenForTheMirror()
        clock.advance(by: retry)
        let back = try await answerTheReturningMirror(mirror, replying: (1904, 672))
        try await awaitPull(on: back.media)
        let (ended, rebuilds) = await (rig.car.mirror.c2pEnded, rig.car.mirror.mirrorRebuilds)
        XCTAssertFalse(ended)
        XCTAssertEqual(rebuilds, 1, "是同一次重建，只是多试了几回")
    }

    /// 视频口是车机自己因为静默超时关的（发出拉帧请求后 10 秒一个字节都没等到）：这种不重建，照旧拆
    /// 整条会话——真车只对「对端关的 / 连接出错」走重建。
    func testAVideoPortTheCarClosedForSilenceIsNotRebuilt() async throws {
        let silence = VirtualEasyConnCar.measuredVideoSilenceTimeout
        let rig = Rig(videoSilenceTimeout: silence, mirrorRebuildDelay: Self.rebuildDelay)
        let phone = try await bringUpAskingForRebuild(rig)
        let clock = rig.clock
        // 车机在等下一帧，手机一个字节都不给。
        try await waitUntil("静默的计时挂上了") { clock.fixturePendingDelays == [silence] }
        clock.advance(by: silence)
        try await waitUntil("车机开始收尾的计时") { clock.fixturePendingDelays.contains(Self.settle) }
        clock.advance(by: Self.settle)
        try await expectClosedByCar(phone.c2p, "整条会话被拆")
        let rebuilds = await rig.car.mirror.mirrorRebuilds
        XCTAssertEqual(rebuilds, 0)
    }

    /// 放下两条口之后、到点之前：业务口没了（会话结束了），或者司机切到了别的界面——到点都不连。
    /// 司机切回来时照常连回来，只连一次。
    func testNoRebuildOnceTheSessionIsOverOrTheDriverHasLeft() async throws {
        let over = Rig(mirrorRebuildDelay: Self.rebuildDelay)
        let hungUp = try await bringUpAskingForRebuild(over)
        let quiet = try over.listenForTheMirror()
        await hungUp.media.transport.close()
        try await expectClosedByCar(hungUp.ctrl, "车机把控制口也放下")
        await hungUp.c2p.transport.close()
        let endedCar = over.car
        try await waitUntil("车机把 C2P 读到头") { await endedCar.mirror.c2pEnded }
        over.clock.advance(by: .seconds(5))
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(quiet.ctrl.count, 0, "会话已经没了：不来连")

        // 断了一条不拆会话的车机（旧行为）也一样：业务口第一条没了，到点不来连。
        let lenient = Rig(mirrorRebuildDelay: Self.rebuildDelay, tearsDown: false)
        let gone = try await bringUpAskingForRebuild(lenient)
        let idle = try lenient.listenForTheMirror()
        await gone.media.transport.close()
        try await expectClosedByCar(gone.ctrl, "车机把控制口也放下")
        await gone.c2p.transport.close()
        let lenientCar = lenient.car
        try await waitUntil("车机把 C2P 读到头") { await lenientCar.mirror.c2pEnded }
        lenient.clock.advance(by: .seconds(5))
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(idle.ctrl.count, 0, "业务口第一条没了：不来连")

        let away = Rig(mirrorRebuildDelay: Self.rebuildDelay)
        let phone = try await bringUpAskingForRebuild(away)
        let mirror = try away.listenForTheMirror()
        await phone.media.transport.close()
        try await expectClosedByCar(phone.ctrl, "车机把控制口也放下")
        await away.car.goToBackground(announceAfter: nil)
        away.clock.advance(by: .seconds(5))
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(mirror.ctrl.count, 0, "司机在别的界面：不来连")
        let car = away.car
        let returning = Task { await car.returnToForeground() }
        let notice = try await nextOnC2P(phone, "车机报回到前台")
        XCTAssertEqual(EasyConnCarStatus.runStatus(in: notice.body), .foreground)
        try await reply(to: notice, on: phone)
        let back = try await answerTheReturningMirror(mirror, replying: (1904, 672))
        try await awaitPull(on: back.media)
        await returning.value
        away.clock.advance(by: .seconds(5))
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(mirror.ctrl.count, 1, "切回来时连了一次，之前排的那次重建没有再连一遍")
    }

    /// 放下两条口之后、到点之前，司机切走又切回来了（切回来时两条口已经连上）：到点时不再连第二遍。
    func testNoSecondReconnectIfTheMirrorCameBackForAnotherReasonInTheMeantime() async throws {
        let rig = Rig(mirrorRebuildDelay: Self.rebuildDelay)
        let phone = try await bringUpAskingForRebuild(rig)
        let mirror = try rig.listenForTheMirror()
        await phone.media.transport.close()
        try await expectClosedByCar(phone.ctrl, "车机把控制口也放下")
        rig.clock.advance(by: .milliseconds(100))
        let car = rig.car
        await car.goToBackground(announceAfter: nil)
        rig.clock.advance(by: .milliseconds(200))
        let returning = Task { await car.returnToForeground() }
        let notice = try await nextOnC2P(phone, "车机报回到前台")
        XCTAssertEqual(EasyConnCarStatus.runStatus(in: notice.body), .foreground)
        try await reply(to: notice, on: phone)
        let back = try await answerTheReturningMirror(mirror, replying: (1904, 672))
        try await awaitPull(on: back.media)
        await returning.value

        // 过了原定重新连的时刻（放下之后 660 毫秒）：投屏应用在前台、业务口也连着，但画面已经连回来了。
        rig.clock.advance(by: .seconds(2))
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(mirror.ctrl.count, 1, "只连了切回来的那一次")
        XCTAssertEqual(mirror.media.count, 1)
    }

    // MARK: - 授权校验

    /// 车机握完业务口之后在 C2P 上做的授权校验：已激活的发 `0x103E0`，没有授权文件的发 `0x103B0`，
    /// 默认不发。已激活的收到「不支持」静默跳过。没有激活的等到这条校验的应答才往下走：是「不支持」，
    /// 它不去连控制口、视频口，100 毫秒之后（差 1 毫秒不拆）把业务口两条关掉——真接收端实测如此。
    func testTheLicenseCheckFollowsTheCarsActivationState() async throws {
        func car(_ license: VirtualEasyConnCar.License) -> (VirtualEasyConnCar, InMemoryFabric, VirtualClock)
        {
            let (fabric, clock) = (InMemoryFabric(), VirtualClock())
            let car = VirtualEasyConnCar(
                width: 1908, height: 672, pullCount: 1_000_000, enforceFirstFrameCheck: true,
                disconnectSettleTime: Self.settle, license: license)
            car.start(env: RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: fabric))
            return (car, fabric, clock)
        }
        @Sendable func next(_ channel: PhoneSide.Channel, _ what: String) async throws
            -> EasyConnFraming.Packet
        {
            let reader = channel.reader
            let packet = try await withTimeout(what, seconds: 10) { try await reader.nextBusiness() }
            return try XCTUnwrap(packet, what)
        }

        // 已激活：查序列号；回「不支持」，照常。
        let (activated, activatedFabric, activatedClock) = car(.activated)
        let first = try await PhoneSide.bringUp(activatedFabric)
        let serial = try await next(first.c2p, "已激活的车机查序列号")
        XCTAssertEqual(serial.command, EasyConnCommand.C2P.checkSN)
        try await first.c2p.transport.send(EasyConnFraming.business(0x8000_0010, extra: serial.extra))
        try await waitUntil("车机收到了应答") { await activated.unansweredC2P().isEmpty }
        activatedClock.advance(by: .seconds(5))
        try await first.awaitPull()
        let (kept, teardowns) = await (activated.mirror.c2pEnded, activated.mirror.notActivatedTeardowns)
        XCTAssertFalse(kept, "会话照常")
        XCTAssertEqual(teardowns, 0)

        // 没有激活：查车机编号；回「不支持」，画面的两条口它不来连，100 毫秒后业务口两条被关。
        let (bare, bareFabric, bareClock) = car(.notActivated)
        let second = try await PhoneSide.bringUpBusinessOnly(bareFabric)
        let uuid = try await next(second.c2p, "没有激活的车机查车机编号")
        XCTAssertEqual(uuid.command, EasyConnCommand.C2P.checkCarUuid)
        try await second.c2p.transport.send(EasyConnFraming.business(0x8000_0010, extra: uuid.extra))
        try await waitUntil("车机决定拆会话") { await bare.mirror.notActivatedTeardowns == 1 }
        XCTAssertEqual(bareClock.pendingDelays, [VirtualEasyConnCar.measuredNotActivatedTeardown])
        XCTAssertEqual(VirtualEasyConnCar.measuredNotActivatedTeardown, .milliseconds(100))
        bareClock.advance(by: .milliseconds(99))
        try await Task.sleep(nanoseconds: 50_000_000)
        let early = await bare.mirror.c2pEnded
        XCTAssertFalse(early, "差 1 毫秒：还没拆")
        bareClock.advance(by: .milliseconds(1))
        for channel in [second.c2p, second.p2c] {
            try await expectClosedByCar(channel, "没有激活：业务口被关")
        }
        let mirrorConnections = await second.mirrorConnections()
        XCTAssertEqual(mirrorConnections, 0, "控制口、视频口它一条都没来连")

        // 仿真里只有「不支持」这一种应答走拆会话这条路——实测到的就是这一种。别的应答真车机怎么处理
        // 没有量过，产品也从不发别的应答；这里只钉住仿真不会因为别的包误拆：它接着把画面的口连上。
        let (trusting, trustingFabric, trustingClock) = car(.notActivated)
        let third = try await PhoneSide.bringUp(trustingFabric) { c2p in
            let asked = try await next(c2p, "没有激活的车机查车机编号")
            try await c2p.transport.send(EasyConnFraming.business(asked.command + 1, extra: asked.extra))
        }
        trustingClock.advance(by: .seconds(5))
        try await third.awaitPull()
        let refusals = await trusting.mirror.notActivatedTeardowns
        XCTAssertEqual(refusals, 0)

        // 默认不查：C2P 上握手之后什么都不发。
        let (plain, plainFabric, _) = car(.unchecked)
        let fourth = try await PhoneSide.bringUp(plainFabric)
        try await fourth.awaitPull()
        let pending = await plain.unansweredC2P()
        XCTAssertEqual(pending, [])
    }

    // MARK: - 头一条会话连控制口之前多等一段

    /// `mirrorDelays` 里排着的会话：业务口两条握完手之后，车机多等那么久才来连控制口（实车上车机应用起来
    /// 之后的头一条会话约 5 秒）。差 1 毫秒它还没来；等的这一段里业务口上的心跳照发。排在表外的会话不等。
    func testASessionListedInMirrorDelaysWaitsThatLongBeforeTheControlPort() async throws {
        XCTAssertEqual(VirtualEasyConnCar.measuredFirstSessionMirrorDelay, .seconds(5))
        func car() -> (VirtualEasyConnCar, InMemoryFabric, VirtualClock) {
            let (fabric, clock) = (InMemoryFabric(), VirtualClock())
            let car = VirtualEasyConnCar(
                width: 1908, height: 672, pullCount: 1_000_000, enforceFirstFrameCheck: true,
                disconnectSettleTime: Self.settle,
                heartbeatInterval: VirtualEasyConnCar.measuredHeartbeatInterval,
                mirrorDelays: [VirtualEasyConnCar.measuredFirstSessionMirrorDelay])
            car.start(env: RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: fabric))
            return (car, fabric, clock)
        }

        // 差 1 毫秒：控制口、视频口一条都还没来连。等的这一段里第 3 秒的心跳照发。
        let (early, earlyFabric, earlyClock) = car()
        let waiting = try await PhoneSide.bringUpBusinessOnly(earlyFabric)
        try await waitUntil("车机开始等了") { early.mirrorDelaysBegun == 1 }
        XCTAssertEqual(
            earlyClock.fixturePendingDelays,
            [
                VirtualEasyConnCar.measuredHeartbeatInterval,
                VirtualEasyConnCar.measuredFirstSessionMirrorDelay,
            ],
            "等的这一段和业务口的心跳都挂在车机自己的定时器上")
        XCTAssertEqual(earlyClock.pendingCount, 0)
        earlyClock.advance(by: .seconds(3))
        let reader = waiting.c2p.reader
        let beat = try await withTimeout("等的这一段里的心跳", seconds: 10) { try await reader.nextBusiness() }
        XCTAssertEqual(beat?.command, 0x7000_0000)
        earlyClock.advance(by: .milliseconds(1999))
        try await Task.sleep(nanoseconds: 50_000_000)
        let tooEarly = await waiting.mirrorConnections()
        XCTAssertEqual(tooEarly, 0, "差 1 毫秒：它还没来连控制口")

        // 等满了才来连，握手照常走完；这台车机的第二条会话不在表里，钟一步不走就连上。
        let (car, fabric, clock) = car()
        let first = try await PhoneSide.bringUp(fabric) { _ in
            try await waitUntil("车机开始等了") { car.mirrorDelaysBegun == 1 }
            clock.advance(by: VirtualEasyConnCar.measuredFirstSessionMirrorDelay)
        }
        try await first.awaitPull()
        for channel in first.all { await channel.transport.close() }
        try await waitUntil("车机发现断开") { await car.mirror.c2pEnded }
        clock.advance(by: Self.settle)
        let began = clock.now()
        let second = try await PhoneSide.bringUp(fabric)
        try await second.awaitPull()
        XCTAssertEqual(clock.now(), began, "第二条会话不等")
        XCTAssertEqual(car.mirrorDelaysBegun, 1)
    }

    /// 等的那一段里手机把业务口关了（这次连接被它收掉了）：等完车机不来连控制口、视频口。之后它回到空闲，
    /// 下一个邀请照常接——那是第二条会话，不在表里，不等。
    func testClosingTheBusinessPortsDuringTheWaitMeansNoMirrorAtAll() async throws {
        let (fabric, clock) = (InMemoryFabric(), VirtualClock())
        let car = VirtualEasyConnCar(
            width: 1908, height: 672, pullCount: 1_000_000, enforceFirstFrameCheck: true,
            disconnectSettleTime: Self.settle,
            mirrorDelays: [VirtualEasyConnCar.measuredFirstSessionMirrorDelay])
        car.start(env: RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: fabric))

        let cut = try await PhoneSide.bringUpBusinessOnly(fabric)
        try await waitUntil("车机开始等了") { car.mirrorDelaysBegun == 1 }
        clock.advance(by: .milliseconds(1500))
        for channel in [cut.c2p, cut.p2c] { await channel.transport.close() }
        try await waitUntil("车机发现业务口断了") { await car.mirror.c2pEnded }
        clock.advance(by: VirtualEasyConnCar.measuredFirstSessionMirrorDelay)
        try await Task.sleep(nanoseconds: 50_000_000)
        let connections = await cut.mirrorConnections()
        XCTAssertEqual(connections, 0, "等完发现业务口已经断了：画面这一路不建")

        let began = clock.now()
        let again = try await PhoneSide.bringUp(fabric)
        try await again.awaitPull()
        XCTAssertEqual(clock.now(), began, "下一条会话不等")
        XCTAssertEqual(car.mirrorDelaysBegun, 1)
    }

    // MARK: - 问手机在哪

    /// 车机问手机在哪（`0x10430`）：请求不带内容；应答是 `0x10431`、里面 `status`（布尔）、`longitude`、
    /// `latitude`（数）三项都在才读得过去。没拿到位置——读不过去（「不支持」、只有 `status` 一项、空体、类型
    /// 不对），或者读得过去但说的是没有位置——就隔 2 秒再问，一共问 3 次（测试台实测：答「没有位置」它照样
    /// 问满 3 次）。拿到了位置就不再问。
    func testTheLocationQueryIsAskedThreeTimesTwoSecondsApartUntilThereIsAFix() async throws {
        let (fabric, clock) = (InMemoryFabric(), VirtualClock())
        let car = VirtualEasyConnCar(
            width: 1908, height: 672, pullCount: 1_000_000, enforceFirstFrameCheck: true,
            disconnectSettleTime: Self.settle)
        car.start(env: RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: fabric))
        let phone = try await PhoneSide.bringUp(fabric)
        try await phone.awaitPull()
        @Sendable func asked(_ what: String) async throws -> EasyConnFraming.Packet {
            let reader = phone.c2p.reader
            let packet = try await withTimeout(what, seconds: 10) { try await reader.nextBusiness() }
            let question = try XCTUnwrap(packet, what)
            XCTAssertEqual(question.command, 0x10430, what)
            XCTAssertEqual(question.body, Data(), "请求不带内容")
            return question
        }
        func answer(_ question: EasyConnFraming.Packet, _ command: UInt32, _ json: String = "") async throws {
            try await phone.c2p.transport.send(
                EasyConnFraming.business(command, Data(json.utf8), extra: question.extra))
        }

        // 头一次就有位置：只问一次，钟不走。经纬度写成整数也算数。
        let fixed = Task { await car.queryPhoneLocation() }
        try await answer(
            try await asked("车机问位置"), 0x10431, #"{"status":true,"longitude":121.5,"latitude":31,"speed":3.0}"#
        )
        let outcome = await fixed.value
        XCTAssertEqual(outcome, .fix(asked: 1))
        XCTAssertEqual(clock.now(), Instant(nanos: 0))

        // 没拿到位置的：每一种都是问 3 次、每次隔 2 秒（一共 4 秒）。
        let noFix = #"{"status":false,"longitude":0.0,"latitude":0.0}"#
        let cases: [(UInt32, String, VirtualEasyConnCar.LocationQueryOutcome)] = [
            (0x10431, noFix, .noFix(asked: 3)),
            (0x8000_0010, "", .unreadable(asked: 3)), (0x10431, "", .unreadable(asked: 3)),
            (0x10431, #"{"status":false}"#, .unreadable(asked: 3)),
            (0x10431, #"{"status":0,"longitude":0.0,"latitude":0.0}"#, .unreadable(asked: 3)),
            (0x10431, #"{"status":false,"longitude":"0","latitude":0.0}"#, .unreadable(asked: 3)),
            (0x10431, #"{"longitude":0.0,"latitude":0.0}"#, .unreadable(asked: 3)),
        ]
        for (command, json, expected) in cases {
            let what = "应答 0x\(String(command, radix: 16)) \(json)"
            let began = clock.now()
            let asking = Task { await car.queryPhoneLocation() }
            for attempt in 1...3 {
                let question = try await asked("\(what)：第 \(attempt) 次问")
                // 等的是「这一次答完之后新挂上的」那只闹钟：答之前记下挂过几只，涨了才算。
                let timers = clock.scheduledCount
                try await answer(question, command, json)
                guard attempt < 3 else { break }
                try await waitUntil("\(what)：车机挂上了 2 秒后再问的闹钟") {
                    clock.scheduledCount > timers
                        && clock.pendingDelays.contains(VirtualEasyConnCar.measuredLocationQueryInterval)
                }
                clock.advance(by: .milliseconds(1999))
                try await Task.sleep(nanoseconds: 20_000_000)
                let pending = await car.unansweredC2P()
                XCTAssertEqual(pending, [], "\(what)：差 1 毫秒，还没再问")
                clock.advance(by: .milliseconds(1))
            }
            let outcome = await asking.value
            XCTAssertEqual(outcome, expected, what)
            XCTAssertEqual(clock.now().nanos - began.nanos, 4_000_000_000, "\(what)：三次一共 4 秒")
        }

        // 第二次才有位置：问两次就停。
        let late = Task { await car.queryPhoneLocation() }
        let first = try await asked("头一次")
        let timers = clock.scheduledCount
        try await answer(first, 0x10431, noFix)
        try await waitUntil("车机挂上了 2 秒后再问的闹钟") {
            clock.scheduledCount > timers
                && clock.pendingDelays.contains(VirtualEasyConnCar.measuredLocationQueryInterval)
        }
        clock.advance(by: .seconds(2))
        try await answer(try await asked("第二次"), 0x10431, #"{"status":true,"longitude":1.5,"latitude":2.5}"#)
        let lateOutcome = await late.value
        XCTAssertEqual(lateOutcome, .fix(asked: 2))
        XCTAssertEqual(VirtualEasyConnCar.measuredLocationQueryInterval, .seconds(2))
        XCTAssertEqual(VirtualEasyConnCar.measuredLocationQueries, 3)
    }

    // MARK: - 给用例对拍用的口

    private func nextOnP2C(_ phone: PhoneSide, _ what: String) async throws -> EasyConnFraming.Packet {
        let reader = phone.p2c.reader
        let packet = try await withTimeout(what, seconds: 10) { try await reader.nextBusiness() }
        return try XCTUnwrap(packet, what)
    }

    /// 手机在业务口第二条上发的心跳，车机处理完一个（答了，或者被拨成不应答、决定不答），
    /// `mirror.p2cHeartbeatsSettled` 加一。`syncP2C()`：车机在这条连接上发一个心跳，手机应答了才返回——
    /// 用例据此知道手机已经把这条连接上此前的东西都处理了；那个应答不算手机发来的不认得的命令。
    /// 车机被拨成不应答时它什么都不发、立刻返回；这条连接断了，正在等的也放行。
    func testSyncP2CReturnsOnceThePhoneHasAnsweredAMarkerOnTheSecondBusinessChannel() async throws {
        let rig = Rig()
        let phone = try await PhoneSide.bringUp(rig.fabric)
        let car = rig.car
        try await phone.p2c.transport.send(EasyConnFraming.business(0x7000_0000, extra: 7))
        let reply = try await nextOnP2C(phone, "车机应答手机的心跳")
        XCTAssertEqual(reply.command, 0x7000_0001)
        XCTAssertEqual(reply.extra, 7)
        try await waitUntil("处理完了一个") { await car.mirror.p2cHeartbeatsSettled == 1 }

        let returned = OneShotSignal()
        Task {
            await car.syncP2C()
            returned.fire()
        }
        let marker = try await nextOnP2C(phone, "车机在业务口第二条上发来对拍的心跳")
        XCTAssertEqual(marker.command, 0x7000_0000)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(returned.isFired, "手机还没应答：不返回")
        try await phone.p2c.transport.send(EasyConnFraming.business(0x7000_0001, extra: marker.extra))
        let done = try await withTimeout("手机应答之后返回", seconds: 10) { await returned.wait() }
        XCTAssertTrue(done)
        let (unsupported, settled) = await (car.mirror.unsupportedP2C, car.mirror.p2cHeartbeatsSettled)
        XCTAssertEqual(unsupported, [], "对拍的应答不算手机发来的不认得的命令")
        XCTAssertEqual(settled, 1, "对拍的那个包不算手机的心跳")

        // 没有在等对拍的应答时，手机发这个号来：照旧是不认得的命令。
        try await phone.p2c.transport.send(EasyConnFraming.business(0x7000_0001))
        let refusal = try await nextOnP2C(phone, "车机回「不支持」")
        XCTAssertEqual(refusal.command, 0x8000_0010)
        let stray = await car.mirror.unsupportedP2C
        XCTAssertEqual(stray, [0x7000_0001])

        // 拨成不应答：心跳照收、不答，照样记一次「处理完」；对拍什么都不发、立刻返回。
        car.setAnswersP2CHeartbeats(false)
        try await phone.p2c.transport.send(EasyConnFraming.business(0x7000_0000, extra: 8))
        try await waitUntil("不答，也记一次处理完") { await car.mirror.p2cHeartbeatsSettled == 2 }
        try await withTimeout("不应答时对拍立刻返回", seconds: 10) { await car.syncP2C() }

        // 等对拍的应答时这条连接断了：放行。
        car.setAnswersP2CHeartbeats(true)
        let released = OneShotSignal()
        Task {
            await car.syncP2C()
            released.fire()
        }
        let second = try await nextOnP2C(phone, "又一个对拍的心跳（拨成不应答期间没有发过）")
        XCTAssertEqual(second.command, 0x7000_0000)
        await phone.p2c.transport.close()
        let freed = try await withTimeout("连接断了之后返回", seconds: 10) { await released.wait() }
        XCTAssertTrue(freed)
    }
}
