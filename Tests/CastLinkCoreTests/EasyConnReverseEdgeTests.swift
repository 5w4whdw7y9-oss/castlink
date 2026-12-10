import CastLinkCore
import CastLinkPorts
import EasyConnProtocol
import EasyConnSink
import XCTest

@testable import Simulation

/// 反向连接栈的错误/边界路径：认证拒绝、协商失败、通道流结束、协商零交集。
final class EasyConnReverseEdgeTests: XCTestCase {

    /// 按真线协议在仿真里把车机四条通道建起来并完成业务握手：接受邀请、应答、
    /// 10922 建两条（C2P 0x10000/0x10010 握手 → P2C 0x20000 握手）、再连控制 10711、视频 10710。
    /// 返回给调用方做各自特定行为；调用方随后需在 ctrl 上发 0x10 配置以完成协商、解除 connect() 阻塞。
    /// `c2pReader` 是握手期建立的读取器（已消费握手应答），要在 C2P 上继续读的用例请复用它，
    /// 不要另建（AsyncStream 单消费者）。
    static func bringUpCar(_ fabric: InMemoryFabric, _ invite: any Transport) async
        -> (
            c2p: any Transport, c2pReader: ChannelReader, p2c: any Transport, ctrl: any Transport,
            media: any Transport
        )?
    {
        let reader = ChannelReader(invite)
        _ = try? await reader.nextBusiness()
        try? await invite.send(EasyConnFraming.business(0x7000_0011, Data("{}".utf8)))
        await invite.close()
        guard let c2p = try? await fabric.connect(to: TransportEndpoint("phone:10922")) else {
            return nil
        }
        let c2pReader = ChannelReader(c2p)
        try? await c2p.send(EasyConnFraming.business(0x10000))
        _ = try? await c2pReader.nextBusiness()  // 0x10001
        try? await c2p.send(EasyConnFraming.business(0x10010, Data("{}".utf8)))
        _ = try? await c2pReader.nextBusiness()  // 0x10011
        guard let p2c = try? await fabric.connect(to: TransportEndpoint("phone:10922")) else {
            return nil
        }
        let p2cReader = ChannelReader(p2c)
        try? await p2c.send(EasyConnFraming.business(0x20000))
        _ = try? await p2cReader.nextBusiness()  // 0x20001
        guard let ctrl = try? await fabric.connect(to: TransportEndpoint("phone:10711")),
            let media = try? await fabric.connect(to: TransportEndpoint("phone:10710"))
        else { return nil }
        return (c2p, c2pReader, p2c, ctrl, media)
    }

    /// 监听口用完必须放掉（端口释放），否则重连在同端口再 listen 会炸。
    /// - 业务口的监听握手走完就关；
    /// - 控制口、视频口的两个会话留着（车机应用从后台回到前台时要往上面连），会话收尾时关。
    /// InMemoryFabric 对已占用端点抛错，所以「同端口能重新 listen」= 监听器确实关了。
    func testConnectReleasesReverseListeners() async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
        let car = VirtualEasyConnCar(width: 2016, height: 756, pullCount: 1)
        car.start(env: env)

        let sink = EasyConnReverseSink()
        var peers: [DiscoveredPeer] = []
        for await p in sink.discover(env: env) { peers.append(p) }
        let session = try await sink.connect(to: try XCTUnwrap(peers.first), env: env)

        // 连上后业务口的监听使命已毕、应已关：同端口能重新 listen 才证明没泄漏。
        let business = try fabric.listen(on: TransportEndpoint("phone:10922"))
        await business.close()
        // 控制口、视频口的监听会话还留着。
        for port in [10711, 10710] {
            XCTAssertThrowsError(try fabric.listen(on: TransportEndpoint("phone:\(port)")), "\(port) 会话还听着") {
                XCTAssertEqual($0 as? TransportError, .addressInUse)
            }
        }
        await session.teardown()
        // 会话收尾之后三个端口都放掉了。
        for port in [10922, 10711, 10710] {
            let relisten = try fabric.listen(on: TransportEndpoint("phone:\(port)"))
            await relisten.close()
        }
    }

    /// 会话自己判了失败（这里是业务口断了）：留着的两个监听口不等上层来收尾，马上放掉——
    /// 上层接着就要在同样的端口上重连。
    func testAFailedSessionFreesItsListenersWithoutWaitingForTeardown() async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
        let car = VirtualEasyConnCar(width: 2016, height: 756, pullCount: 1)
        car.start(env: env)
        let sink = EasyConnReverseSink()
        let peer = DiscoveredPeer(id: "car:10930", name: "亿连车机", sinkID: sink.id)
        let session = try await withTimeout("连上虚拟车机", seconds: 10) {
            try await sink.connect(to: peer, env: env)
        }

        await car.dropSession()
        try await withTimeout("会话判失败", seconds: 10) { await session.closed() }
        try await waitUntil("两个监听口放掉了", timeoutSeconds: 10) {
            guard let ctrl = try? fabric.listen(on: TransportEndpoint("phone:10711")) else { return false }
            await ctrl.close()
            guard let media = try? fabric.listen(on: TransportEndpoint("phone:10710")) else { return false }
            await media.close()
            return true
        }
        await session.teardown()
    }

    /// 邀请里 phoneType 必须是 "iOS"：车机据此判传输类型，"iPhone" 会被判成安卓、
    /// 走错分支。本用例连上后断言车机把我们判成 iOS WiFi App（把 sink 发的 phoneType 改回 "iPhone"
    /// 本用例立刻失败）。
    func testInviteIsClassifiedAsIOSTransport() async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
        let car = VirtualEasyConnCar(width: 2016, height: 756, pullCount: 1)
        car.start(env: env)

        let sink = EasyConnReverseSink()
        var peers: [DiscoveredPeer] = []
        for await p in sink.discover(env: env) { peers.append(p) }
        let session = try await sink.connect(to: try XCTUnwrap(peers.first), env: env)

        let transport = await car.mirror.transportClass
        XCTAssertEqual(transport, .iosWifiApp, "手机必须声明 iOS，否则车机走安卓分支")
        await session.teardown()
    }

    /// 发帧封顶：帧超过单帧大小上限（`3×协商 w×h/2`）就丢弃并要关键帧，不发给接收端。
    func testOversizedFrameIsDroppedAndSmallFrameDelivered() async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
        // 16×16 → 单帧上限 3×16×16/2 = 384 字节。
        let car = VirtualEasyConnCar(width: 16, height: 16, pullCount: 1)
        car.start(env: env)
        let sink = EasyConnReverseSink()
        var peers: [DiscoveredPeer] = []
        for await p in sink.discover(env: env) { peers.append(p) }
        let session = try await sink.connect(to: try XCTUnwrap(peers.first), env: env)
        XCTAssertEqual(session.negotiated.width, 16)

        // 超限大帧（裸 Annex-B AU > 384）：应被丢弃。
        let big = Data([0, 0, 0, 1, 0x65] + Array(repeating: UInt8(0xAB), count: 1200))
        try await session.send(.video(VideoFrame(codec: .h264, annexB: big, ptsNanos: 0, keyframe: true)))
        // 正常小帧（远小于上限）：应送达。车机只收到这一帧，证明超限大帧被丢弃。
        let small = Data([0, 0, 0, 1, 0x65, 0x01, 0x02])
        try await session.send(.video(VideoFrame(codec: .h264, annexB: small, ptsNanos: 0, keyframe: true)))
        try await waitUntil { await car.recorder.videoCount() == 1 }
        let count = await car.recorder.videoCount()
        XCTAssertEqual(count, 1, "超界大帧被丢、只有小帧送达")
        await session.teardown()
    }

    /// 重连补帧整链：第一次会话发一个关键帧（被缓存）；掉线重连后，会话协商同尺寸即把缓存的
    /// 关键帧立刻补发给车机——车机先解出上一帧画面、不黑屏干等源补新 IDR。
    func testReconnectPrimesCachedKeyframe() async throws {
        let fabric = InMemoryFabric()
        let clock = VirtualClock()
        let env = RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: fabric)
        let car = VirtualEasyConnCar(
            width: 2016, height: 756, pullCount: 1, enforceFirstFrameCheck: true, reconnectable: true)
        car.start(env: env)
        let sink = EasyConnReverseSink()
        var peers: [DiscoveredPeer] = []
        for await p in sink.discover(env: env) { peers.append(p) }
        let peer = try XCTUnwrap(peers.first)

        // 第一次连接：发带 SPS/PPS 的关键帧（协商尺寸 2016×752）→ 被缓存。
        let session1 = try await sink.connect(to: peer, env: env)
        XCTAssertEqual(session1.negotiated.width, 2016)
        XCTAssertEqual(session1.negotiated.height, 752)
        let kf = SyntheticH264.keyframe(displayWidth: 2016, displayHeight: 752)
        try await session1.send(.video(VideoFrame(codec: .h264, annexB: kf, ptsNanos: 0, keyframe: true)))
        try await waitUntil { await car.recorder.videoCount() == 1 }
        await session1.teardown()
        // 同一台车机上一次会话刚收尾，宿要留一段冷却才再发邀请；让时间过去。
        clock.advance(by: try XCTUnwrap(EasyConnReverseSink.defaultInviteCooldown))

        // 重连：协商同尺寸后应立即补发缓存的关键帧（车机拉到的第 2 帧 = 补发的那一个）。
        let session2 = try await sink.connect(to: peer, env: env)
        try await waitUntil { await car.recorder.videoCount() == 2 }
        let frames = await car.recorder.frames.compactMap { frame -> VideoFrame? in
            if case .video(let video) = frame { return video }
            return nil
        }
        XCTAssertEqual(frames.count, 2)
        XCTAssertEqual(frames[1].annexB, frames[0].annexB, "重连补发的就是缓存的上一关键帧")
        await session2.teardown()
    }

    /// 垫帧只管同一次投屏里的重连：新的一次投屏开始（`castBegins`），上一次留下的那幅画面不再发给车机。
    ///
    /// 若缓存跨投屏不清空，下一次开投尚未出画时会先把上一次投屏留下的旧画面推给车机并停住。
    func testANewCastDoesNotShowThePictureLeftByThePreviousOne() async throws {
        let (fabric, clock, notes) = (InMemoryFabric(), VirtualClock(), RecordingNotes())
        let env = RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: fabric, notes: notes)
        let car = VirtualEasyConnCar(
            width: 2016, height: 756, pullCount: 1, enforceFirstFrameCheck: true, reconnectable: true)
        car.start(env: env)
        // 没有画面时压 1 毫秒（真实时间）就回空帧。
        let sink = EasyConnReverseSink(pullHoldNanos: 1_000_000)
        var peers: [DiscoveredPeer] = []
        for await p in sink.discover(env: env) { peers.append(p) }
        let peer = try XCTUnwrap(peers.first)
        let cooldown = try XCTUnwrap(EasyConnReverseSink.defaultInviteCooldown)
        @Sendable func primed() -> [String] {
            notes.notes(about: "easyconn.video.primed").map { note in
                note.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
            }
        }

        // 第一次投屏：一条会话，发了一个关键帧。
        sink.castBegins()
        let first = try await sink.connect(to: peer, env: env)
        let picture = SyntheticH264.keyframe(displayWidth: 2016, displayHeight: 752)
        try await first.send(.video(VideoFrame(codec: .h264, annexB: picture, ptsNanos: 0, keyframe: true)))
        try await waitUntil { await car.recorder.videoCount() == 1 }
        await first.teardown()
        XCTAssertEqual(primed(), [], "头一条会话没有可垫的")
        clock.advance(by: cooldown)

        // 同一次投屏里重连：照旧拿上一个关键帧垫着，记一笔（这一幅是多久以前的、多大）。
        let again = try await sink.connect(to: peer, env: env)
        try await waitUntil { await car.recorder.videoCount() == 2 }
        try await waitUntil("垫帧记了一笔") { primed().count == 1 }
        let wire = EasyConnMirrorVideo.wireFrame(annexB: picture)
        XCTAssertEqual(primed(), ["why=reconnect ageMs=\(cooldown.nanos / 1_000_000) bytes=\(wire.count)"])
        await again.teardown()
        clock.advance(by: cooldown)

        // 新的一次投屏（内容源还一帧没出）：车机来要，拿到的是空帧，不是上一次的那幅画面。
        sink.castBegins()
        let next = try await sink.connect(to: peer, env: env)
        try await waitUntil("车机来要了几次，答的都是空帧") { (next.pullStats?.emptyPulls ?? 0) >= 3 }
        let pictures = await car.recorder.videoCount()
        XCTAssertEqual(pictures, 2, "新的一次投屏没有把上一次的画面发给车机")
        let stats = try XCTUnwrap(next.pullStats)
        XCTAssertLessThanOrEqual(stats.pulls - stats.emptyPulls, 0, "应答过的每一次都是空帧")
        XCTAssertEqual(primed().count, 1, "没有再垫")
        await next.teardown()
    }

    func testInviteRejected() async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
        // 坏车机：读到邀请后回错误应答。
        fabric.serve(TransportEndpoint("car:10930")) { invite in
            Task {
                let reader = ChannelReader(invite)
                _ = try? await reader.nextBusiness()
                try? await invite.send(EasyConnFraming.business(0x1234_5678))
            }
        }
        let sink = EasyConnReverseSink()
        var peers: [DiscoveredPeer] = []
        for await p in sink.discover(env: env) { peers.append(p) }
        let peer = try XCTUnwrap(peers.first)
        do {
            _ = try await sink.connect(to: peer, env: env)
            XCTFail("应因邀请被拒而抛错")
        } catch let error as ProtocolError {
            guard case .authenticationFailed = error else {
                return XCTFail("应为 authenticationFailed，实际 \(error)")
            }
        }
    }

    /// 邀请应答里明确写着 status 为假：也是拒绝。
    func testInviteAnsweredWithStatusFalseIsARejection() async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
        fabric.serve(TransportEndpoint("car:10930")) { invite in
            Task {
                _ = try? await ChannelReader(invite).nextBusiness()
                try? await invite.send(
                    EasyConnFraming.business(0x7000_0011, Data(#"{"status":false}"#.utf8)))
            }
        }
        let sink = EasyConnReverseSink()
        let peer = DiscoveredPeer(id: "car:10930", name: "拒绝的车机", sinkID: sink.id)
        do {
            _ = try await withTimeout("被拒绝应当立刻有结论", seconds: 10) {
                try await sink.connect(to: peer, env: env)
            }
            XCTFail("应因邀请被拒而抛错")
        } catch ProtocolError.authenticationFailed {
        }
    }

    /// 车机没应答就把邀请连接关了（它正在重启、邀请端口背后还没有人时就是这样）：这不是拒绝，
    /// 报「连接断了」。以前也报成「车机拒绝邀请」，真车重启期间界面会给出误导的提示。
    func testInviteConnectionClosedWithoutAnAnswerIsNotARejection() async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
        fabric.serve(TransportEndpoint("car:10930")) { invite in
            Task {
                _ = try? await ChannelReader(invite).nextBusiness()
                await invite.close()
            }
        }
        let sink = EasyConnReverseSink()
        let peer = DiscoveredPeer(id: "car:10930", name: "不应答的车机", sinkID: sink.id)
        do {
            _ = try await withTimeout("连接被关应当立刻有结论", seconds: 10) {
                try await sink.connect(to: peer, env: env)
            }
            XCTFail("邀请没有得到应答，不该连上")
        } catch let error as TransportError {
            XCTAssertEqual(error, .closed)
        }
        // 失败之后三个监听口都放掉了：同一端口能立刻再听。
        for port in [10922, 10711, 10710] {
            let listener = try fabric.listen(on: TransportEndpoint("phone:\(port)"))
            await listener.close()
        }
    }

    func testNegotiationFailsOnClosedCtrl() async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
        // 坏车机：接受邀请、反连四通道，但控制通道不发配置直接关闭 → 协商失败。
        fabric.serve(TransportEndpoint("car:10930")) { invite in
            Task {
                guard let ch = await Self.bringUpCar(fabric, invite) else { return }
                await ch.ctrl.close()  // 控制通道立即关闭，不发 0x10
            }
        }
        let sink = EasyConnReverseSink()
        var peers: [DiscoveredPeer] = []
        for await p in sink.discover(env: env) { peers.append(p) }
        let peer = try XCTUnwrap(peers.first)
        do {
            _ = try await sink.connect(to: peer, env: env)
            XCTFail("控制通道无配置应协商失败")
        } catch let error as ProtocolError {
            guard case .negotiationFailed = error else {
                return XCTFail("应为 negotiationFailed，实际 \(error)")
            }
        }
    }

    /// 控制口没发配置就关了，报的必须**每一次**都是「协商失败」，不能时而变成笼统的「连接已断」。
    /// 「握手途中通道断了立刻失败」那条路和协商失败这条路会同时得出结论，谁先到就报谁——曾经
    /// 300 次里有 16 次报错了原因。重复 100 次，把这种赛跑抓出来。
    func testClosedCtrlBeforeConfigReportsNegotiationFailureEveryTime() async throws {
        var wrong: [String] = []
        for round in 0..<100 {
            let fabric = InMemoryFabric()
            let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
            fabric.serve(TransportEndpoint("car:10930")) { invite in
                Task {
                    guard let ch = await Self.bringUpCar(fabric, invite) else { return }
                    await ch.ctrl.close()
                }
            }
            let sink = EasyConnReverseSink()
            var peers: [DiscoveredPeer] = []
            for await p in sink.discover(env: env) { peers.append(p) }
            do {
                _ = try await sink.connect(to: try XCTUnwrap(peers.first), env: env)
                wrong.append("第 \(round) 轮：居然连上了")
            } catch let error as ProtocolError {
                if case .negotiationFailed = error { continue }
                wrong.append("第 \(round) 轮：\(error)")
            } catch {
                wrong.append("第 \(round) 轮：\(error)")
            }
        }
        XCTAssertEqual(wrong, [], "应全部是 negotiationFailed")
    }

    func testChannelReaderEndOfStream() async throws {
        let (a, b) = InMemoryTransport.pair()
        let reader = ChannelReader(b)
        await a.close()  // a 关闭 → b.incoming 结束（无数据）
        let exact = await reader.readExact(10)
        XCTAssertNil(exact, "流结束时 readExact 返回 nil")
        let frame = await reader.readPulledFrame()
        XCTAssertNil(frame, "流结束时 readPulledFrame 返回 nil")
    }

    func testChannelReaderZeroLengthPulledFrame() async throws {
        let (a, b) = InMemoryTransport.pair()
        let reader = ChannelReader(b)
        try await a.send(EasyConnFraming.le(0))  // 长度前缀 0 → 空帧
        let frame = await reader.readPulledFrame()
        XCTAssertEqual(frame, Data(), "长度 0 返回空帧而非 nil")
    }

    func testChannelReaderFubsPacketEdges() async throws {
        // totalLen=0 → 空（本次无帧）。
        var (a, b) = InMemoryTransport.pair()
        var reader = ChannelReader(b)
        try await a.send(EasyConnFraming.le(0))
        let empty = await reader.readFubsPacket()
        XCTAssertEqual(empty, Data())

        // totalLen 超限 → nil。
        (a, b) = InMemoryTransport.pair()
        reader = ChannelReader(b)
        try await a.send(EasyConnFraming.le(UInt32(EasyConnFraming.maxPayload + 1)))
        let oversized = await reader.readFubsPacket()
        XCTAssertNil(oversized)

        // totalLen 合法但流中断 → nil。
        (a, b) = InMemoryTransport.pair()
        reader = ChannelReader(b)
        try await a.send(EasyConnFraming.le(100) + Data(count: 10))
        await a.close()
        let truncated = await reader.readFubsPacket()
        XCTAssertNil(truncated)

        // 线级封帧：4 字节长度前缀 + 帧体 → readFubsPacket 返回帧体（不含前缀）。
        (a, b) = InMemoryTransport.pair()
        reader = ChannelReader(b)
        let body = try Fubs264.encode(nalUnits: [Data([0x41, 0x9A])], avcC: nil)
        try await a.send(EasyConnFraming.pullFrame(body))
        let got = await reader.readFubsPacket()
        XCTAssertEqual(got, body, "返回去掉前缀的帧体，正是 Fubs264 容器本身")
    }

    /// 覆盖会话各通道的「其它分支」：非视频帧被忽略、未知业务命令走 default、
    /// 控制通道坏配置被跳过、媒体通道非 0x72 被跳过、空队列拉帧返回空帧。
    func testSessionMiscBranches() async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)

        let config = EasyConnCapture.encode(EasyConnCapture.Config(width: 2016, height: 756))

        fabric.serve(TransportEndpoint("car:10930")) { invite in
            Task {
                guard let ch = await Self.bringUpCar(fabric, invite) else { return }
                // 控制：先发合法配置完成协商，再发坏配置（截断 body）被跳过。
                try? await ch.ctrl.send(EasyConnFraming.control(0x10, config))
                try? await ch.ctrl.send(EasyConnFraming.control(0x10, Data([1, 2, 3, 4])))
                // 业务：未知命令走 default 分支。
                try? await ch.c2p.send(EasyConnFraming.business(0x0009_9999))
                // 媒体：非 0x72 被跳过，然后 0x72 拉空队列 → 空帧。
                try? await ch.media.send(EasyConnFraming.control(0x0099))
                try? await ch.media.send(EasyConnFraming.control(0x72))
            }
        }

        let sink = EasyConnReverseSink()
        var peers: [DiscoveredPeer] = []
        for await p in sink.discover(env: env) { peers.append(p) }
        let session = try await sink.connect(to: try XCTUnwrap(peers.first), env: env)
        XCTAssertEqual(session.negotiated.width, 2016)

        // 非视频帧（音频）被 send 忽略，不入队、不抛错。
        let audio = AudioFrame(
            encoding: .pcm, payload: Data([1, 2, 3, 4]), ptsNanos: 0, sampleRate: 48000, channels: 2)
        try await session.send(.audio(audio))
        try await session.send(.meta(StreamMeta(.teardown)))

        await session.teardown()
    }

    /// 新双业务连接模型的韧性：车机只建业务 #1（C2P）并完成握手，却从不建业务 #2（P2C）→
    /// 连接应限时失败（不永久挂在等 P2C 上），且失败后三端口都已释放（可重新 listen，无泄漏）。
    func testBizSecondConnectionNeverArrivesTimesOutAndReleasesPorts() async throws {
        let fabric = InMemoryFabric()
        let clock = VirtualClock()
        let env = RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: fabric)
        let firstChannelUp = OneShotSignal()
        fabric.serve(TransportEndpoint("car:10930")) { invite in
            Task {
                let reader = ChannelReader(invite)
                _ = try? await reader.nextBusiness()
                try? await invite.send(EasyConnFraming.business(0x7000_0011, Data("{}".utf8)))
                await invite.close()
                // 只建 C2P 并完成握手，故意不建 P2C。
                guard let c2p = try? await fabric.connect(to: TransportEndpoint("phone:10922"))
                else { return }
                let c2pReader = ChannelReader(c2p)
                try? await c2p.send(EasyConnFraming.business(0x10000))
                _ = try? await c2pReader.nextBusiness()
                firstChannelUp.fire()
                // 之后保持 C2P 打开但不再建任何通道。
                while let packet = try? await c2pReader.nextBusiness() { _ = packet }
            }
        }
        let sink = EasyConnReverseSink(handshakeTimeoutNanos: 150_000_000)
        var peers: [DiscoveredPeer] = []
        for await p in sink.discover(env: env) { peers.append(p) }
        let peer = try XCTUnwrap(peers.first)
        // 握手的时限按运行环境的时钟计：等第一条业务连接握完手、宿停在等第二条上，再把时间推过时限。
        let connecting = Task { try await sink.connect(to: peer, env: env) }
        _ = try await withTimeout("车机的第一条业务连接握完手", seconds: 10) { await firstChannelUp.wait() }
        try await Self.advance(clock, by: .milliseconds(150), whenTimersAre: [150, 500])
        do {
            _ = try await withTimeout("到握手时限有结论", seconds: 10) { try await connecting.value }
            XCTFail("只建 C2P、不建 P2C 应限时失败")
        } catch let error as ProtocolError {
            guard case .timedOut = error else { return XCTFail("应为 timedOut，实际 \(error)") }
        }
        // 失败后三端口都应已释放：能重新 listen 才证明没泄漏（InMemoryFabric 对占用端点抛错）。
        for port in [10922, 10711, 10710] {
            let relisten = try fabric.listen(on: TransportEndpoint("phone:\(port)"))
            await relisten.close()
        }
    }

    /// 车机应答邀请后不反连任何端口 → 限时后结束，而不是永久挂起；报的是「答应了邀请却没有反连」
    /// （计数与记录的核对在 `EasyConnConnectFailureTests`）。
    func testConnectTimesOutWhenCarNeverReverseConnects() async throws {
        let fabric = InMemoryFabric()
        let clock = VirtualClock()
        let env = RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: fabric)
        fabric.serve(TransportEndpoint("car:10930")) { invite in
            Task {
                let reader = ChannelReader(invite)
                _ = try? await reader.nextBusiness()
                try? await invite.send(EasyConnFraming.business(0x7000_0011, Data("{}".utf8)))
            }
        }
        let sink = EasyConnReverseSink(handshakeTimeoutNanos: 100_000_000)
        var peers: [DiscoveredPeer] = []
        for await p in sink.discover(env: env) { peers.append(p) }
        let peer = try XCTUnwrap(peers.first)
        let connecting = Task { try await sink.connect(to: peer, env: env) }
        // 邀请已被答应，宿在等反连：时钟上是握手的时限（100ms）和重发间隔（500ms）。
        try await Self.advance(clock, by: .milliseconds(100), whenTimersAre: [100, 500])
        do {
            _ = try await withTimeout("到握手时限有结论", seconds: 10) { try await connecting.value }
            XCTFail("不反连应超时")
        } catch let error as SinkConnectError {
            XCTAssertEqual(error, .invitedButNoCallback(invitesSent: 1, invitesAccepted: 1))
        }
    }

    /// 车机三路都连上但控制通道保持沉默（不关闭、不发 0x10）→ 看门狗超时。
    func testNegotiationTimesOutWhenCtrlSilent() async throws {
        let fabric = InMemoryFabric()
        let clock = VirtualClock()
        let env = RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: fabric)
        fabric.serve(TransportEndpoint("car:10930")) { invite in
            Task {
                guard let ch = await Self.bringUpCar(fabric, invite) else { return }
                _ = (ch.c2p, ch.p2c, ch.ctrl, ch.media)  // 全部保持打开但控制通道沉默（不发 0x10）
            }
        }
        let sink = EasyConnReverseSink(handshakeTimeoutNanos: 100_000_000)
        var peers: [DiscoveredPeer] = []
        for await p in sink.discover(env: env) { peers.append(p) }
        let peer = try XCTUnwrap(peers.first)
        let connecting = Task { try await sink.connect(to: peer, env: env) }
        // 控制口连上之后等视频配置的看门狗才挂上：时钟上是握手的时限、看门狗（都是 100ms）和重发间隔。
        try await Self.advance(clock, by: .milliseconds(100), whenTimersAre: [100, 100, 500])
        do {
            _ = try await withTimeout("到时限有结论", seconds: 10) { try await connecting.value }
            XCTFail("控制通道沉默应超时")
        } catch let error as ProtocolError {
            guard case .timedOut = error else { return XCTFail("应为 timedOut，实际 \(error)") }
        }
    }

    /// 等时钟上挂着的定时器各还有多久到点正好是 `millis`（说明宿已经停在要等的那一步），再把时间推过去。
    /// 握手的时限按运行环境的时钟计，虚拟时钟不推就永远不到点。
    private static func advance(
        _ clock: VirtualClock, by span: TimeSpan, whenTimersAre millis: [Int64],
        file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let expected = millis.sorted().map { TimeSpan.milliseconds($0) }
        try await waitUntil("宿停在要等的那一步", timeoutSeconds: 10, file: file, line: line) {
            clock.pendingDelays == expected
        }
        clock.advance(by: span)
    }

    // MARK: - 握手里排在前头的旧控制口

    /// 假车机里真的那条控制口，连同它的读取器（单消费者：车机那头读过的接着由用例读）。
    private final class RealControl: @unchecked Sendable {
        private let lock = NSLock()
        private var held: (transport: any Transport, reader: ChannelReader)?
        func set(_ transport: any Transport, _ reader: ChannelReader) {
            lock.withLock { held = (transport, reader) }
        }
        var value: (transport: any Transport, reader: ChannelReader)? { lock.withLock { held } }
    }

    /// 摆一台车机：应答邀请之后，先往控制口塞一条「发一包完整的 `0x10` 就关」的死连接（车机上一次尝试留下的
    /// 那条——它连上控制口就发 `0x10`，收尾时把它关了），再照常建这一次的业务口、控制口和视频口。
    ///
    /// - Parameter videoWaitsForControlReply: 这一次真的那条控制口收到 `0x11`（我们对它那包 `0x10` 的应答）
    ///   之后才连视频口——真车机是这样，控制口握完才连视频口。false：不等，连上控制口紧接着就连视频口。
    private static func serveACarWithAStaleControlQueuedAhead(
        _ fabric: InMemoryFabric, config: Data, videoWaitsForControlReply: Bool, real: RealControl
    ) {
        fabric.serve(TransportEndpoint("car:10930")) { invite in
            Task {
                let reader = ChannelReader(invite)
                _ = try? await reader.nextBusiness()
                try? await invite.send(EasyConnFraming.business(0x7000_0011, Data("{}".utf8)))
                await invite.close()
                if let stale = try? await fabric.connect(to: TransportEndpoint("phone:10711")) {
                    try? await stale.send(EasyConnFraming.control(0x10, config))
                    await stale.close()
                }
                guard let c2p = try? await fabric.connect(to: TransportEndpoint("phone:10922")) else {
                    return
                }
                let c2pReader = ChannelReader(c2p)
                try? await c2p.send(EasyConnFraming.business(0x10000))
                _ = try? await c2pReader.nextBusiness()
                try? await c2p.send(EasyConnFraming.business(0x10010, Data("{}".utf8)))
                _ = try? await c2pReader.nextBusiness()
                guard let p2c = try? await fabric.connect(to: TransportEndpoint("phone:10922")) else {
                    return
                }
                let p2cReader = ChannelReader(p2c)
                try? await p2c.send(EasyConnFraming.business(0x20000))
                _ = try? await p2cReader.nextBusiness()
                guard let ctrl = try? await fabric.connect(to: TransportEndpoint("phone:10711")) else {
                    return
                }
                let ctrlReader = ChannelReader(ctrl)
                real.set(ctrl, ctrlReader)
                try? await ctrl.send(EasyConnFraming.control(0x10, config))
                if videoWaitsForControlReply {
                    // 等我们应答这一条上的 `0x10`：没人从监听里取这条的话，这里等不到，视频口也就不会连。
                    while let packet = try? await ctrlReader.nextControl() {
                        if packet.command == 0x11 { break }
                    }
                }
                guard let media = try? await fabric.connect(to: TransportEndpoint("phone:10710")) else {
                    return
                }
                _ = (c2p, p2c, media)
            }
        }
    }

    /// 真的那条控制口正由宿读着、答着：在它上面发一个心跳 `0x40`，等到 `0x41`。没被换上（没人读它）的话
    /// 等不到。
    private func assertTheRealControlIsServed(
        _ real: RealControl, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let held = try XCTUnwrap(real.value, "真的那条控制口连上了", file: file, line: line)
        try await held.transport.send(EasyConnFraming.control(0x40))
        try await withTimeout("真的那条控制口上的心跳得到了应答", seconds: 10, file: file, line: line) {
            while let packet = try await held.reader.nextControl() {
                if packet.command == 0x41 { return }
            }
            throw TransportError.closed
        }
    }

    /// 握手里认控制口，不能按「谁先排在监听里」认：上一次尝试留下的死连接可能还排在前头。
    ///
    /// 控制口、视频口的监听在一次 `connect()` 里是固定的那几个（车机应用从后台回来还要往上连）。车机上一次
    /// 尝试收尾时关掉的那条控制口，手机这边可能还没取走——它是「一包完整的 0x10 + 结束」，排在监听里。这一次
    /// 业务口握完去取控制口，取到的是它：先读到 0x10、配置照常谈完，然后才读到结束——照老规矩这是「控制口
    /// 断了」，整轮握手报 `TransportError.closed`；车机这一次真正的控制口排在后面没人取，它等不到我们对它
    /// 那包 0x10 的应答，也就不去连视频口（把每条消息垫慢着跑时抓到：车机晚 30 毫秒收到控制口上的
    /// 东西时就这样）。
    ///
    /// 这里摆成确定的，车机照真的来：这一次的控制口收到 0x11 才连视频口。握手应当把那条先到的作废（它比
    /// 这一次的业务口第二条还早连上来，不可能是这一次的），取到的是真的那条，把它握完。谁早谁晚比的是连接
    /// 建起来时编的号（`Transport.establishedOrder`），不看谁先被取、谁先被读，所以机器挤的时候也一样。
    func testAStaleControlQueuedAheadIsDroppedSoTheRealOneIsAnsweredAndTheHandshakeCompletes() async throws {
        let fabric = InMemoryFabric()
        let notes = RecordingNotes()
        let env = RuntimeEnv(
            clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric, notes: notes)
        let config = EasyConnCapture.encode(EasyConnCapture.Config(width: 2016, height: 756))
        let real = RealControl()
        Self.serveACarWithAStaleControlQueuedAhead(
            fabric, config: config, videoWaitsForControlReply: true, real: real)
        let sink = EasyConnReverseSink()
        var peers: [DiscoveredPeer] = []
        for await p in sink.discover(env: env) { peers.append(p) }
        let peer = try XCTUnwrap(peers.first)

        let session = try await withTimeout("丢掉死的控制口、把真的那条握完", seconds: 10) {
            try await sink.connect(to: peer, env: env)
        }
        // 作废的是控制口上比业务口第二条还早连上来的那一条，只这一条；视频口上没有。
        XCTAssertEqual(
            notes.notes(about: "easyconn.callback.stale").map { "\($0["port"] ?? "?") \($0["n"] ?? "?")" },
            ["10711 1"])
        try await assertTheRealControlIsServed(real)
        XCTAssertEqual(notes.notes(about: "easyconn.mirror.closed").count, 0, "作废的那条不算「画面的口断了」")
        await session.teardown()
    }

    /// 同一件事，车机不等应答、连上控制口紧接着就连视频口（手写的假车机多是这样）：握手这时凑得齐
    /// 「一条控制口 + 一条视频口」。之前是握手拿那条死的凑齐了、刚报成功，会话紧接着就被它的收尾判了掉线，
    /// 真的那条排在监听里没人理。现在那条死的先被作废，握手用的是真的那条，会话照常。
    func testAStaleControlQueuedAheadDoesNotKillTheSessionWhenTheVideoPortConnectsRegardless() async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
        let config = EasyConnCapture.encode(EasyConnCapture.Config(width: 2016, height: 756))
        let real = RealControl()
        Self.serveACarWithAStaleControlQueuedAhead(
            fabric, config: config, videoWaitsForControlReply: false, real: real)
        let sink = EasyConnReverseSink()
        var peers: [DiscoveredPeer] = []
        for await p in sink.discover(env: env) { peers.append(p) }
        let peer = try XCTUnwrap(peers.first)

        let session = try await withTimeout("握手走完", seconds: 10) {
            try await sink.connect(to: peer, env: env)
        }
        try await assertTheRealControlIsServed(real)
        // 会话没被判掉线：还能往里送画面。
        try await session.send(
            .video(
                VideoFrame(codec: .h264, annexB: Data([0, 0, 0, 1, 0x65, 0x88]), ptsNanos: 0, keyframe: true))
        )
        await session.teardown()
    }

    /// 车机停拉、积压到队深上限而清队时，会话应通过 inputEvents 发出 keyframeRequest。
    /// 核的是这个机制，所以队深和预取都显式给小的值，不用产品的默认值。
    func testBacklogEmitsKeyframeRequest() async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
        let config = EasyConnCapture.encode(
            EasyConnCapture.Config(width: 2016, height: 756))
        let frozenConfig = config
        fabric.serve(TransportEndpoint("car:10930")) { invite in
            Task {
                guard let ch = await Self.bringUpCar(fabric, invite) else { return }
                _ = ch.media  // 永不拉帧
                try? await ch.ctrl.send(EasyConnFraming.control(0x10, frozenConfig))
            }
        }
        let sink = EasyConnReverseSink(maxDepth: 8, prefetch: 1)
        var peers: [DiscoveredPeer] = []
        for await p in sink.discover(env: env) { peers.append(p) }
        let session = try await sink.connect(to: try XCTUnwrap(peers.first), env: env)

        // 会话的第一帧得是关键帧（在它之前的增量帧宿不发）：它被预取送走。
        try await session.send(
            .video(
                VideoFrame(codec: .h264, annexB: Data([0, 0, 0, 1, 0x65, 0x88]), ptsNanos: 0, keyframe: true))
        )
        // maxDepth 8 → 需再多发几帧才让队列真正溢出清队。多发到 12 稳妥。
        let delta = Data([0, 0, 0, 1, 0x41, 0x9A])
        for _ in 0..<12 {
            try await session.send(
                .video(VideoFrame(codec: .h264, annexB: delta, ptsNanos: 0, keyframe: false)))
        }
        let collector = Task { () -> Bool in
            for await event in session.inputEvents where event == .keyframeRequest { return true }
            return false
        }
        let timeout = Task {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            collector.cancel()
        }
        let got = await collector.value
        timeout.cancel()
        XCTAssertTrue(got, "积压清队应发出 keyframeRequest")
        await session.teardown()
    }

    /// 产品的默认值下，队深上限只是内存的保险：车机不拉、时钟不走（没有帧超龄）时，积压一秒多的帧
    /// 不清队、不要关键帧；一直积到上限才清。默认预取 4、队深 64：前 4 帧被预取送走，之后排到 64 帧，
    /// 所以第 69 帧入队时才溢出。
    func testDefaultDepthIsASafetyBoundNotAPolicy() async throws {
        XCTAssertEqual(EasyConnReverseSink.defaultPrefetch, 4)
        XCTAssertEqual(EasyConnReverseSink.defaultMaxDepth, 64)
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
        let frozenConfig = EasyConnCapture.encode(EasyConnCapture.Config(width: 2016, height: 756))
        fabric.serve(TransportEndpoint("car:10930")) { invite in
            Task {
                guard let ch = await Self.bringUpCar(fabric, invite) else { return }
                _ = ch.media  // 永不拉帧
                try? await ch.ctrl.send(EasyConnFraming.control(0x10, frozenConfig))
            }
        }
        let sink = EasyConnReverseSink()
        var peers: [DiscoveredPeer] = []
        for await p in sink.discover(env: env) { peers.append(p) }
        let session = try await sink.connect(to: try XCTUnwrap(peers.first), env: env)
        let delta = Data([0, 0, 0, 1, 0x41, 0x9A])
        func sendDeltas(_ count: Int) async throws {
            for _ in 0..<count {
                try await session.send(
                    .video(VideoFrame(codec: .h264, annexB: delta, ptsNanos: 0, keyframe: false)))
            }
        }

        // 68 帧（第一帧是关键帧——在它之前的增量帧宿不发）：4 帧预取送走，64 帧在队里，
        // 正好到上限但还没溢出。
        try await session.send(
            .video(
                VideoFrame(codec: .h264, annexB: Data([0, 0, 0, 1, 0x65, 0x88]), ptsNanos: 0, keyframe: true))
        )
        try await sendDeltas(67)
        // 第 69 帧入队：溢出，清队并要关键帧。
        try await sendDeltas(1)
        await session.teardown()  // 结束事件流，下面把发生过的事件全部读出来
        var keyframeRequests = 0
        for await event in session.inputEvents where event == .keyframeRequest { keyframeRequests += 1 }
        XCTAssertEqual(keyframeRequests, 1, "积到队深上限才清队，而且只清这一次")
    }

    /// 上一条的另一半：只积压 68 帧（没到上限）时，一次关键帧请求都没有。
    func testDefaultQueueDoesNotClearOnABacklogBelowTheBound() async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
        let frozenConfig = EasyConnCapture.encode(EasyConnCapture.Config(width: 2016, height: 756))
        fabric.serve(TransportEndpoint("car:10930")) { invite in
            Task {
                guard let ch = await Self.bringUpCar(fabric, invite) else { return }
                _ = ch.media  // 永不拉帧
                try? await ch.ctrl.send(EasyConnFraming.control(0x10, frozenConfig))
            }
        }
        let sink = EasyConnReverseSink()
        var peers: [DiscoveredPeer] = []
        for await p in sink.discover(env: env) { peers.append(p) }
        let session = try await sink.connect(to: try XCTUnwrap(peers.first), env: env)
        // 第一帧是关键帧（在它之前的增量帧宿不发），后面 67 帧增量。
        try await session.send(
            .video(
                VideoFrame(codec: .h264, annexB: Data([0, 0, 0, 1, 0x65, 0x88]), ptsNanos: 0, keyframe: true))
        )
        let delta = Data([0, 0, 0, 1, 0x41, 0x9A])
        for _ in 0..<67 {
            try await session.send(
                .video(VideoFrame(codec: .h264, annexB: delta, ptsNanos: 0, keyframe: false)))
        }
        await session.teardown()
        var keyframeRequests = 0
        for await event in session.inputEvents where event == .keyframeRequest { keyframeRequests += 1 }
        XCTAssertEqual(keyframeRequests, 0, "68 帧没到队深上限：不清队")
    }

    /// 超龄丢弃整链：车机先拉走关键帧，之后停拉一阵（虚拟钟推进过阈值），再恢复拉帧；
    /// 这一拉应拿到「空帧」（过期增量被跳过）并触发 keyframeRequest，而不是把过期画面交上去。
    /// 核的是超龄这个机制，预取显式给 1：预取大的话这三帧会在车机拉之前全被送走，队里没有可过期的帧。
    func testStaleBacklogEmitsKeyframeRequestOnResume() async throws {
        let clock = VirtualClock()
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: fabric)
        let config = EasyConnCapture.encode(
            EasyConnCapture.Config(width: 2016, height: 756))
        let frozenConfig = config

        // 车机：握手后拉 1 帧（吃掉关键帧），把拉到的帧长度回报给测试，再按测试节奏继续拉。
        final class PullBox: @unchecked Sendable {
            let lock = NSLock()
            var media: (any Transport)?
            var lengths: [Int] = []
        }
        let box = PullBox()
        fabric.serve(TransportEndpoint("car:10930")) { invite in
            Task {
                guard let ch = await Self.bringUpCar(fabric, invite) else { return }
                box.lock.withLock { box.media = ch.media }
                try? await ch.ctrl.send(EasyConnFraming.control(0x10, frozenConfig))
            }
        }

        let sink = EasyConnReverseSink(maximumFrameAge: .milliseconds(200), prefetch: 1)
        var peers: [DiscoveredPeer] = []
        for await p in sink.discover(env: env) { peers.append(p) }
        let session = try await sink.connect(to: try XCTUnwrap(peers.first), env: env)

        func media() -> (any Transport)? { box.lock.withLock { box.media } }
        func pullOnce() async -> Data? {
            guard let media = media() else { return nil }
            let reader = ChannelReader(media)
            try? await media.send(EasyConnFraming.control(0x72))
            return await reader.readFubsPacket()
        }
        // 等反连三通道就绪。
        var attempts = 0
        while media() == nil {
            attempts += 1
            if attempts > 2000 { return XCTFail("车机未反连视频通道") }
            try await Task.sleep(nanoseconds: 2_000_000)
        }

        // 关键帧 + 两增量入队（t=0）。
        let startCode = Data([0, 0, 0, 1])
        try await session.send(
            .video(
                VideoFrame(
                    codec: .h264, annexB: startCode + Data([0x65, 0x01]), ptsNanos: 0,
                    keyframe: true)))
        for i in 0..<2 {
            try await session.send(
                .video(
                    VideoFrame(
                        codec: .h264, annexB: startCode + Data([0x41, UInt8(i)]), ptsNanos: 0,
                        keyframe: false)))
        }
        // 车机拉第一帧：应拿到关键帧（非空）。
        var first: Data?
        attempts = 0
        while first == nil || first?.isEmpty == true {
            first = await pullOnce()
            attempts += 1
            if attempts > 2000 { return XCTFail("应拉到关键帧") }
            if first?.isEmpty == true { try await Task.sleep(nanoseconds: 2_000_000) }
        }
        XCTAssertFalse(first?.isEmpty ?? true, "首拉应是关键帧（非空）")

        // 停拉期间虚拟钟推进过阈值：队里两增量变成过期。
        clock.advance(by: .milliseconds(300))

        // 恢复拉帧：过期增量被跳过 → 空帧，且会话发 keyframeRequest。
        let keyframeRequested = Task { () -> Bool in
            for await event in session.inputEvents where event == .keyframeRequest { return true }
            return false
        }
        var sawEmpty = false
        attempts = 0
        while !sawEmpty {
            let pulled = await pullOnce()
            if pulled?.isEmpty == true { sawEmpty = true }
            attempts += 1
            if attempts > 2000 { break }
            if !sawEmpty { try await Task.sleep(nanoseconds: 2_000_000) }
        }
        XCTAssertTrue(sawEmpty, "过期增量应被跳过，恢复拉帧时回空帧")

        let timeout = Task {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            keyframeRequested.cancel()
        }
        let requested = await keyframeRequested.value
        timeout.cancel()
        XCTAssertTrue(requested, "超龄跳帧应触发 keyframeRequest")
        await session.teardown()
    }

    /// 未实现的 C2P 请求应回 unSupport(0x80000010) 并回显 seq，让车机立即失败而非等超时。
    func testUnknownC2PRequestGetsUnSupport() async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)

        final class ReplyBox: @unchecked Sendable {
            let lock = NSLock()
            var unsupported: [UInt32] = []
        }
        let box = ReplyBox()

        let config = EasyConnCapture.encode(
            EasyConnCapture.Config(width: 2016, height: 756))
        let frozenConfig = config

        fabric.serve(TransportEndpoint("car:10930")) { invite in
            Task {
                guard let ch = await Self.bringUpCar(fabric, invite) else { return }
                try? await ch.ctrl.send(EasyConnFraming.control(0x10, frozenConfig))
                // 单向事件（0x102B0 vehicleInfo）→ 不应有任何回包。
                try? await ch.c2p.send(EasyConnFraming.business(0x0001_02B0, extra: 9))
                // 查天气（0x10630，未实现）→ 应收 unSupport 回显 seq=7。
                try? await ch.c2p.send(EasyConnFraming.business(0x0001_0630, extra: 7))
                while let packet = try? await ch.c2pReader.nextBusiness() {
                    if packet.command == 0x8000_0010 {
                        box.lock.withLock { box.unsupported.append(packet.extra) }
                    }
                }
            }
        }

        let sink = EasyConnReverseSink()
        var peers: [DiscoveredPeer] = []
        for await p in sink.discover(env: env) { peers.append(p) }
        let session = try await sink.connect(to: try XCTUnwrap(peers.first), env: env)
        var attempts = 0
        while box.lock.withLock({ !box.unsupported.contains(7) }) {
            attempts += 1
            if attempts > 2000 { return XCTFail("应收到 unSupport 回显 seq") }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        // 单向事件（先发的 seq=9）不应收到 unSupport：
        // 若对它也回了包，会先于/伴随 seq=7 到达。
        let replies = box.lock.withLock { box.unsupported }
        XCTAssertFalse(replies.contains(9), "单向事件 0x102B0 不应回 unSupport")
        await session.teardown()
    }

    /// 扩展协议信封（0x10600）：嵌套实体按键被路由成输入事件，请求方向回 0x10601。
    func testExtendedEnvelopeButton() async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)

        final class AckBox: @unchecked Sendable {
            let lock = NSLock()
            var acks: [UInt32] = []
        }
        let box = AckBox()

        let config = EasyConnCapture.encode(
            EasyConnCapture.Config(width: 2016, height: 756))
        let frozenConfig = config

        fabric.serve(TransportEndpoint("car:10930")) { invite in
            Task {
                guard let ch = await Self.bringUpCar(fabric, invite) else { return }
                try? await ch.ctrl.send(EasyConnFraming.control(0x10, frozenConfig))
                let envelope = EasyConnExtended.Envelope(
                    subcommand: EasyConnButton.command, channel: 1, request: 1, response: 0,
                    payload: Data("{\"code\":4177,\"type\":2}".utf8))
                try? await ch.c2p.send(
                    EasyConnFraming.business(
                        EasyConnExtended.command, EasyConnExtended.encode(envelope), extra: 5))
                while let packet = try? await ch.c2pReader.nextBusiness() {
                    if packet.command == EasyConnExtended.replyCommand {
                        box.lock.withLock { box.acks.append(packet.extra) }
                    }
                }
            }
        }

        let sink = EasyConnReverseSink()
        var peers: [DiscoveredPeer] = []
        for await p in sink.discover(env: env) { peers.append(p) }
        let session = try await sink.connect(to: try XCTUnwrap(peers.first), env: env)
        var event: InputEvent?
        for await received in session.inputEvents {
            event = received
            break
        }
        XCTAssertEqual(event, .key(KeyEvent(.volumeDown)), "扩展信封内按键应路由")
        var attempts = 0
        while box.lock.withLock({ !box.acks.contains(5) }) {
            attempts += 1
            if attempts > 2000 { return XCTFail("应收到 0x10601 回显 seq") }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        await session.teardown()
    }

    /// 业务口第一条（C2P）由车机发起、严格一问一答：车机发一个请求、读一个回包，再发下一个。
    /// 手机在这条通道上只回包（带着请求的序号），自己不主动发任何东西。多发一个，车机此后每次读到的都是
    /// 错位的回包——真接收端上实测过：手机每 4 秒往上面发一个心跳，4 秒之后车机的每条命令都报回包不对，
    /// 实体返回键也在其中。这里的车机照真车的读法：两个请求之间隔一会儿，然后只读一个包当回包。
    func testOnTheCarInitiatedChannelThePhoneOnlyAnswers() async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
        let frozenConfig = EasyConnCapture.encode(EasyConnCapture.Config(width: 2016, height: 756))
        // 心跳、扩展信封（里面包一个按键）、实体返回键（真车的原样载荷）、再一个心跳。
        let envelope = EasyConnExtended.Envelope(
            subcommand: EasyConnButton.command, channel: 1, request: 1, response: 0,
            payload: Data(#"{"code":4177,"type":2}"#.utf8))
        let requests: [(command: UInt32, body: Data)] = [
            (0x7000_0000, Data()),
            (EasyConnExtended.command, EasyConnExtended.encode(envelope)),
            (EasyConnButton.command, Data(#"{"code":4224,"type":2}"#.utf8)),
            (0x7000_0000, Data()),
        ]

        final class ReplyLog: @unchecked Sendable {
            let lock = NSLock()
            var replies: [String] = []
            var done = false
        }
        let log = ReplyLog()
        fabric.serve(TransportEndpoint("car:10930")) { invite in
            Task {
                guard let ch = await Self.bringUpCar(fabric, invite) else { return }
                try? await ch.ctrl.send(EasyConnFraming.control(0x10, frozenConfig))
                for (index, request) in requests.enumerated() {
                    try? await Task.sleep(nanoseconds: 30_000_000)
                    try? await ch.c2p.send(
                        EasyConnFraming.business(request.command, request.body, extra: UInt32(100 + index)))
                    let reply = try? await ch.c2pReader.nextBusiness()
                    let text = reply.map { "0x\(String($0.command, radix: 16)) 序号 \($0.extra)" } ?? "连接断了"
                    log.lock.withLock { log.replies.append(text) }
                }
                log.lock.withLock { log.done = true }
            }
        }

        let sink = EasyConnReverseSink()
        var peers: [DiscoveredPeer] = []
        for await p in sink.discover(env: env) { peers.append(p) }
        let session = try await sink.connect(to: try XCTUnwrap(peers.first), env: env)
        try await waitUntil("车机问完四个请求", timeoutSeconds: 10) { log.lock.withLock { log.done } }
        await session.teardown()

        XCTAssertEqual(
            log.lock.withLock { log.replies },
            ["0x70000001 序号 100", "0x10601 序号 101", "0x10351 序号 102", "0x70000001 序号 103"],
            "每个请求读到的都该是它自己的回包")
    }

    /// 车机每 2 秒问一次「手机应用能不能联网」（0x10750）：按它期待的格式回 0x10751 {"status":0}（带回序号）。
    /// 以前回的是「不支持」，车机每次记一条告警。答的是「不能」。
    func testNetworkingCapabilityCheckIsAnsweredInTheFormatTheCarExpects() async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
        let frozenConfig = EasyConnCapture.encode(EasyConnCapture.Config(width: 2016, height: 756))

        final class ReplyBox: @unchecked Sendable {
            let lock = NSLock()
            var reply: EasyConnFraming.Packet?
            var done = false
        }
        let box = ReplyBox()
        fabric.serve(TransportEndpoint("car:10930")) { invite in
            Task {
                guard let ch = await Self.bringUpCar(fabric, invite) else { return }
                try? await ch.ctrl.send(EasyConnFraming.control(0x10, frozenConfig))
                try? await ch.c2p.send(EasyConnFraming.business(EasyConnNetworkingCheck.command, extra: 9))
                let reply = try? await ch.c2pReader.nextBusiness()
                box.lock.withLock {
                    box.reply = reply
                    box.done = true
                }
            }
        }
        let sink = EasyConnReverseSink()
        let peer = DiscoveredPeer(id: "car:10930", name: "手写车机", sinkID: sink.id)
        let session = try await sink.connect(to: peer, env: env)
        try await waitUntil("车机读到回包", timeoutSeconds: 10) { box.lock.withLock { box.done } }
        await session.teardown()

        let reply = try XCTUnwrap(box.lock.withLock { box.reply })
        XCTAssertEqual(reply.command, EasyConnNetworkingCheck.replyCommand)
        XCTAssertEqual(reply.extra, 9)
        let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: reply.body) as? [String: Int])
        XCTAssertEqual(body, ["status": 0], "车机按整数读 status：0 是不能联网")
    }

    /// 协商结果里带不带声音，照宿声明的能力来：声明要就带，声明不要就不带。默认是要（车机收网络音频）。
    func testNegotiatedFormatCarriesAudioOnlyIfTheSinkDeclaresItWantsAudio() async throws {
        XCTAssertTrue(EasyConnReverseSink().capabilities.wantsAudio, "默认收声音")
        for wantsAudio in [true, false] {
            let fabric = InMemoryFabric()
            let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
            let car = VirtualEasyConnCar(width: 2016, height: 756, pullCount: 1)
            car.start(env: env)
            let sink = EasyConnReverseSink(
                capabilities: SinkCapabilities(
                    codecs: [.h264], maxWidth: 2016, maxHeight: 756, maxFPS: 30, wantsAudio: wantsAudio,
                    sendsInput: true))
            XCTAssertEqual(sink.capabilities.wantsAudio, wantsAudio)
            let peer = DiscoveredPeer(id: "car:10930", name: "亿连车机", sinkID: sink.id)
            let session = try await sink.connect(to: peer, env: env)
            XCTAssertEqual(session.negotiated.hasAudio, wantsAudio)
            await session.teardown()
        }
    }

    /// 整条会话走下来（握手、推帧、车机发完它的回传、收尾），虚拟车机在 C2P 上对过账：
    /// 手机发来的包全是车机请求的回包，没有一个是它自己主动发的。
    func testAWholeSessionPutsNothingUnaskedOnTheCarInitiatedChannel() async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
        let car = VirtualEasyConnCar(width: 2016, height: 756, pullCount: 3)
        car.start(env: env)
        let sink = EasyConnReverseSink()
        var peers: [DiscoveredPeer] = []
        for await p in sink.discover(env: env) { peers.append(p) }
        let session = try await sink.connect(to: try XCTUnwrap(peers.first), env: env)
        for index in 0..<3 {
            let frame = VideoFrame(
                codec: .h264, annexB: Data([0, 0, 0, 1, 0x65, UInt8(index)]), ptsNanos: 0, keyframe: true)
            try await session.send(.video(frame))
        }
        try await waitUntil("车机发完默认回传", timeoutSeconds: 10) { await car.mirror.repliesSent }
        // 会话再空转一小会儿：有周期性主动发包的话，给它机会发出来。
        try await Task.sleep(nanoseconds: 100_000_000)
        await session.teardown()
        try await waitUntil("车机把 C2P 读到头", timeoutSeconds: 10) { await car.mirror.c2pEnded }

        let unsolicited = await car.mirror.unsolicitedC2P
        XCTAssertEqual(unsolicited, [], "手机不该在 C2P 上主动发包")
    }

    /// 车机掉线：协商后车机关掉媒体/业务通道 → 会话应让 send 抛 closed（而不是把帧默默丢进死队列），
    /// 这样上层 SessionCoordinator 才会去重连。
    func testSendThrowsAfterCarDisconnects() async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
        let config = EasyConnCapture.encode(
            EasyConnCapture.Config(width: 2016, height: 756))
        let frozenConfig = config
        let phoneConnected = OneShotSignal()

        fabric.serve(TransportEndpoint("car:10930")) { invite in
            Task {
                guard let ch = await Self.bringUpCar(fabric, invite) else { return }
                try? await ch.ctrl.send(EasyConnFraming.control(0x10, frozenConfig))
                // 等手机这边握手走完（`connect` 返回了）再整体掉线（关掉所有通道）。不能等一段固定的真实时间：
                // 机器忙的时候那段时间不够握手走完，通道断在握手中途，`connect` 自己就抛「连接已断」了。
                _ = await phoneConnected.wait()
                await ch.c2p.close()
                await ch.p2c.close()
                await ch.ctrl.close()
                await ch.media.close()
            }
        }

        let sink = EasyConnReverseSink()
        var peers: [DiscoveredPeer] = []
        for await p in sink.discover(env: env) { peers.append(p) }
        let session = try await sink.connect(to: try XCTUnwrap(peers.first), env: env)
        phoneConnected.fire()

        // 掉线后某次 send 应抛 closed（不保证第一次就抛，故限次重试）。
        var threw = false
        let delta = Data([0, 0, 0, 1, 0x41, 0x9A])
        for _ in 0..<2000 {
            do {
                try await session.send(
                    .video(VideoFrame(codec: .h264, annexB: delta, ptsNanos: 0, keyframe: false)))
            } catch {
                threw = true
                break
            }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTAssertTrue(threw, "车机掉线后 send 应抛错以触发重连")
        await session.teardown()
    }

    /// 车机音频配置查询（C2P 0x10020）→ 手机回 0x10021；不回的话车机音频初始化会
    /// 连续重试。原来走 default 回了 unSupport(0x80000010)。
    func testAudioConfigQueryGetsReply() async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
        let config = EasyConnCapture.encode(EasyConnCapture.Config(width: 2016, height: 756))
        final class ReplyBox: @unchecked Sendable {
            let lock = NSLock()
            var replies: [UInt32] = []
        }
        let box = ReplyBox()
        fabric.serve(TransportEndpoint("car:10930")) { invite in
            Task {
                guard let ch = await Self.bringUpCar(fabric, invite) else { return }
                try? await ch.ctrl.send(EasyConnFraming.control(0x10, config))
                // 车机发音频配置（autoChangeToBT:false 等）→ 期待 0x10021，不是 unSupport。
                let body = Data("{\"autoChangeToBT\":false,\"music\":true}".utf8)
                try? await ch.c2p.send(EasyConnFraming.business(0x0001_0020, body, extra: 3))
                while let packet = try? await ch.c2pReader.nextBusiness() {
                    if packet.command == 0x0001_0021 || packet.command == 0x8000_0010 {
                        box.lock.withLock { box.replies.append(packet.command) }
                    }
                }
            }
        }
        let sink = EasyConnReverseSink()
        var peers: [DiscoveredPeer] = []
        for await p in sink.discover(env: env) { peers.append(p) }
        let session = try await sink.connect(to: try XCTUnwrap(peers.first), env: env)
        var attempts = 0
        while box.lock.withLock({ !box.replies.contains(0x0001_0021) }) {
            attempts += 1
            if attempts > 2000 { return XCTFail("音频配置应回 0x10021") }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTAssertFalse(
            box.lock.withLock { box.replies.contains(0x8000_0010) }, "不应对 0x10020 回 unSupport")
        await session.teardown()
    }

    /// 握手途中已建好的通道断了，这次连接不可能成了：应立刻以「连接已断」失败，不等满握手时限。
    /// 车机握完第一条业务连接就把它关掉、不再建第二条。握手时限给 30 秒，要求 10 秒内出结果
    /// （实际是毫秒级）——改之前会干等 30 秒才报超时。
    func testChannelDroppedBeforeAllChannelsAreUpFailsAtOnce() async throws {
        let fabric = InMemoryFabric()
        let clock = VirtualClock()
        let env = RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: fabric)
        fabric.serve(TransportEndpoint("car:10930")) { invite in
            Task {
                let reader = ChannelReader(invite)
                _ = try? await reader.nextBusiness()
                try? await invite.send(EasyConnFraming.business(0x7000_0011, Data("{}".utf8)))
                await invite.close()
                guard let c2p = try? await fabric.connect(to: TransportEndpoint("phone:10922")) else {
                    return
                }
                try? await c2p.send(EasyConnFraming.business(0x10000))
                _ = try? await ChannelReader(c2p).nextBusiness()  // 0x10001
                await c2p.close()  // 握到一半，这条连接没了；第二条业务连接永远不来
            }
        }
        let sink = EasyConnReverseSink(handshakeTimeoutNanos: 30_000_000_000)
        var peers: [DiscoveredPeer] = []
        for await p in sink.discover(env: env) { peers.append(p) }
        let peer = try XCTUnwrap(peers.first)

        // 连两次：第二次同样立刻失败，说明第一次失败后三个监听口都放掉了（占着的话 listen 会先抛别的错）。
        for attempt in 1...2 {
            do {
                try await withTimeout("第 \(attempt) 次：通道已断，connect 应立刻有结论", seconds: 10) {
                    _ = try await sink.connect(to: peer, env: env)
                }
                XCTFail("第 \(attempt) 次：握手途中通道断了，connect 不该成功")
            } catch let error as TransportError {
                XCTAssertEqual(error, .closed, "第 \(attempt) 次")
            }
            // 车机连上过一条通道，这次失败的尝试也算一次会话：再邀请之前宿要留冷却，让时间过去。
            clock.advance(by: try XCTUnwrap(EasyConnReverseSink.defaultInviteCooldown))
        }
    }

    /// 四条通道都连上了、正等车机发视频配置时视频口断了：同样立刻失败，不等满时限。
    /// （这一步等的是协商结果，它必须能随握手被放弃而立刻返回。）
    func testChannelDroppedWhileWaitingForTheVideoConfigFailsAtOnce() async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
        fabric.serve(TransportEndpoint("car:10930")) { invite in
            Task {
                guard let ch = await Self.bringUpCar(fabric, invite) else { return }
                // 不发 0x10 配置；把视频口关掉，控制口和业务口留着。
                await ch.media.close()
            }
        }
        let sink = EasyConnReverseSink(handshakeTimeoutNanos: 30_000_000_000)
        var peers: [DiscoveredPeer] = []
        for await p in sink.discover(env: env) { peers.append(p) }
        let peer = try XCTUnwrap(peers.first)
        do {
            try await withTimeout("视频口已断，connect 应立刻有结论", seconds: 10) {
                _ = try await sink.connect(to: peer, env: env)
            }
            XCTFail("握手途中通道断了，connect 不该成功")
        } catch let error as TransportError {
            XCTAssertEqual(error, .closed)
        }
    }

    /// 协商后只断控制通道（10711）、业务口还通着：先等车机把它连回来（它可能只是在重建画面那一路），
    /// 等满时限都没有 → 会话标记失败、send 抛 closed，触发整会话重连。断之前不发视频，证明是 ctrl 断导致。
    /// 这里判活关着：手写的车机握完手就不出声，开着的话 6 秒就先因为没动静判了。
    func testCtrlChannelDropTriggersSessionFailure() async throws {
        let fabric = InMemoryFabric()
        let clock = VirtualClock()
        let env = RuntimeEnv(clock: clock, random: DeterministicRandom(), fabric: fabric)
        let config = EasyConnCapture.encode(EasyConnCapture.Config(width: 2016, height: 756))
        final class CtrlBox: @unchecked Sendable {
            let lock = NSLock()
            var ctrl: (any Transport)?
        }
        let box = CtrlBox()
        fabric.serve(TransportEndpoint("car:10930")) { invite in
            Task {
                guard let ch = await Self.bringUpCar(fabric, invite) else { return }
                try? await ch.ctrl.send(EasyConnFraming.control(0x10, config))
                box.lock.withLock { box.ctrl = ch.ctrl }
            }
        }
        let sink = EasyConnReverseSink(livenessTimeout: nil)
        var peers: [DiscoveredPeer] = []
        for await p in sink.discover(env: env) { peers.append(p) }
        let session = try await sink.connect(to: try XCTUnwrap(peers.first), env: env)
        XCTAssertEqual(session.negotiated.width, 2016)

        // 只关控制通道（不碰业务/视频）。
        var attempts = 0
        while box.lock.withLock({ box.ctrl }) == nil {
            attempts += 1
            if attempts > 2000 { return XCTFail("车机未连上控制通道") }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        await box.lock.withLock({ box.ctrl })?.close()

        // 控制口被关、业务口还通着：不马上判。先过「告知」那一段（1.5 秒），再等到满 10 秒，
        // 车机一直没把它连回来，才按掉线处理。每一段都等会话把那个定时器挂上了再拨钟。
        let notice = EasyConnReverseSink.defaultMirrorRecoveryNotice
        let rest = TimeSpan(nanos: EasyConnReverseSink.defaultMirrorReturnLimit.nanos - notice.nanos)
        try await waitUntil("会话开始等车机把控制口连回来") { clock.pendingDelays == [notice] }
        clock.advance(by: notice)
        try await waitUntil("过了告知的时刻，接着等到满时限") { clock.pendingDelays == [rest] }
        clock.advance(by: TimeSpan(nanos: rest.nanos - 1_000_000))
        try await session.send(
            .video(
                VideoFrame(
                    codec: .h264, annexB: Data([0, 0, 0, 1, 0x41, 0x9A]), ptsNanos: 0, keyframe: false)))
        clock.advance(by: .milliseconds(1))

        // 之后某次 send 应抛 closed（触发整会话重连）。
        var threw = false
        let delta = Data([0, 0, 0, 1, 0x41, 0x9A])
        for _ in 0..<2000 {
            do {
                try await session.send(
                    .video(VideoFrame(codec: .h264, annexB: delta, ptsNanos: 0, keyframe: false)))
            } catch {
                threw = true
                break
            }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTAssertTrue(threw, "控制通道断开应让 send 抛错以触发整会话重连")
        await session.teardown()
    }

    /// 排定时器的那一下还没返回，钟就走过了它：到点的回调在 `schedule` 里当场跑完，排它的那一头这才拿到句柄。
    ///
    /// 真手机上对应的是进程正好在「排上定时器」和「记下它的句柄」两句之间被冻住、醒来时已经过点——到点的回调
    /// 和排它的那一头谁先往下走不一定。虚拟钟下不用冻：用例一看到钟上有那只定时器就拨钟，排它的那个任务可能
    /// 还没轮到记句柄。只对头一只正好 `delay` 这么长的定时器这样做。
    private final class ClockThatRunsPastATimerWhileItIsBeingScheduled: TimeSource, @unchecked Sendable {
        let base: VirtualClock
        private let lock = NSLock()
        private var delay: TimeSpan?

        init(_ base: VirtualClock, overrunning delay: TimeSpan) {
            self.base = base
            self.delay = delay
        }

        func now() -> Instant { base.now() }

        func schedule(after: TimeSpan, _ work: @escaping @Sendable () -> Void) -> CancelToken {
            let token = base.schedule(after: after, work)
            let overrun = lock.withLock { () -> Bool in
                guard delay == after else { return false }
                delay = nil
                return true
            }
            if overrun { base.advance(by: after) }
            return token
        }
    }

    /// 等车机把控制口连回来的那一段分两截计时：先 1.5 秒（到点告诉上层「正在恢复画面」），再到满 10 秒（到点
    /// 按掉线处理）。第一截的定时器到点时，排它的那一头可能还没把它的句柄记下（见上面那只钟）。到点的回调照常
    /// 排上第二截；排第一截的那一头随后才来记句柄——它不能把第二截刚排上的那只当成「原来那只」撤掉。撤了的话
    /// 这一段等待就再没有谁来叫醒：车机不连回来，会话一直停在「正在恢复画面」，不判掉线、不重连。
    ///
    /// `testCtrlChannelDropTriggersSessionFailure` 整包挤着跑时撞到过的就是这个（等不到第二截的定时器，钟上
    /// 一只被测代码的定时器都没有）。
    func testTheWaitForTheCarKeepsItsSecondTimerWhenTheFirstFiresBeforeItsHandleIsRecorded() async throws {
        let fabric = InMemoryFabric()
        let base = VirtualClock()
        let notice = EasyConnReverseSink.defaultMirrorRecoveryNotice
        let rest = TimeSpan(nanos: EasyConnReverseSink.defaultMirrorReturnLimit.nanos - notice.nanos)
        let notes = RecordingNotes()
        let env = RuntimeEnv(
            clock: ClockThatRunsPastATimerWhileItIsBeingScheduled(base, overrunning: notice),
            random: DeterministicRandom(), fabric: fabric, notes: notes)
        let config = EasyConnCapture.encode(EasyConnCapture.Config(width: 2016, height: 756))
        final class Car: @unchecked Sendable {
            private let lock = NSLock()
            private var held:
                (c2p: any Transport, p2c: any Transport, ctrl: any Transport, media: any Transport)?
            func keep(
                _ c2p: any Transport, _ p2c: any Transport, _ ctrl: any Transport, _ media: any Transport
            ) {
                lock.withLock { held = (c2p, p2c, ctrl, media) }
            }
            var ctrl: (any Transport)? { lock.withLock { held?.ctrl } }
        }
        // 四条连接都由车机留着（业务口、视频口一直开着），只把控制口关掉。
        let car = Car()
        fabric.serve(TransportEndpoint("car:10930")) { invite in
            Task {
                guard let ch = await Self.bringUpCar(fabric, invite) else { return }
                try? await ch.ctrl.send(EasyConnFraming.control(0x10, config))
                car.keep(ch.c2p, ch.p2c, ch.ctrl, ch.media)
            }
        }
        let sink = EasyConnReverseSink(livenessTimeout: nil)
        var peers: [DiscoveredPeer] = []
        for await p in sink.discover(env: env) { peers.append(p) }
        let peer = try XCTUnwrap(peers.first)
        let session = try await withTimeout("连上手写的车机", seconds: 10) {
            try await sink.connect(to: peer, env: env)
        }
        try await waitUntil("车机那头四条连接都留好了", timeoutSeconds: 10) { car.ctrl != nil }

        let mark = base.scheduledCount
        await car.ctrl?.close()
        // 第一截的定时器在排的时候就到点了（钟已经走过 1.5 秒）。第二截得还挂着：记号之后新挂的、此刻正好还剩
        // 8.5 秒的那一只（`VirtualClock.newTimer`）。先等到第一截的回调走完再问——它排第二截在先、记这一笔在后。
        try await waitUntil("第一截到点、告诉了上层正在恢复画面", timeoutSeconds: 10) {
            notes.notes(about: "easyconn.mirror.waiting").count == 1
        }
        let armed = await base.newTimer(since: mark, lasting: rest, withinSeconds: 3)
        XCTAssertTrue(armed, "第二截的定时器还挂着")

        // 车机一直没把控制口连回来：等满时限，按掉线处理。
        base.advance(by: rest)
        try await withTimeout("等满了：会话判掉线", seconds: 10) { await session.closed() }
        XCTAssertEqual(notes.notes(about: "easyconn.mirror.lost").count, 1)
        await session.teardown()
    }

    func testNegotiationZeroIntersection() {
        let source = SourceCapabilities(
            codecs: [.h264], maxWidth: 0, maxHeight: 1080, maxFPS: 30, providesAudio: false)
        let sink = SinkCapabilities(
            codecs: [.h264], maxWidth: 1920, maxHeight: 1080, maxFPS: 30, wantsAudio: false,
            sendsInput: true)
        XCTAssertThrowsError(try FormatNegotiator.negotiate(source: source, sink: sink))
    }
}
