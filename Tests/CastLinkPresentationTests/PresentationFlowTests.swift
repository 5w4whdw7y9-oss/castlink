import CastLinkAppCore
import CastLinkCore
import CastLinkPorts
import CastLinkPresentation
import EasyConnSink
import Foundation
import Simulation
import XCTest

private let carServiceID = ServiceInstanceID(name: "EasyConn", type: ServiceType("_EasyConn._tcp"))

/// 真 `CastController` 在仿真里跑：虚拟钟、内存网络、服务目录、合成编码器，外加一台虚拟亿连车机。
private struct World {
    let clock = VirtualClock()
    let directory = InMemoryServiceDirectory()
    let runtime: RuntimeEnv

    init() {
        runtime = RuntimeEnv(
            clock: clock, random: DeterministicRandom(), fabric: InMemoryFabric(clock: clock),
            serviceBrowser: directory, videoEncoders: SyntheticVideoEncoderFactory())
    }

    func controller() -> CastController {
        let steady = SourceOption(id: SourceID("synthetic.steady")) { SteadySource() }
        return CastController(
            CastEnvironment(
                runtime: runtime, sinks: [EasyConnReverseSink()], sources: [steady],
                store: InMemoryKeyValueStore()))
    }

    /// 起一台虚拟车机，监听邀请口。
    func startCar() {
        VirtualEasyConnCar(
            inviteEndpoint: TransportEndpoint(host: "192.168.43.77", port: 10930), width: 1908, height: 672,
            pullCount: 50, enforceFirstFrameCheck: true, reconnectable: true
        ).start(env: runtime)
    }

    /// 让车机出现在网络上（只是广播；有没有车在听是另一回事）。
    func announceCar() {
        directory.publish(
            ServiceInstance(
                id: carServiceID, addresses: ["192.168.43.77"], port: 49850,
                txt: ["ec_name": "我的车", "port": "10930", "huid": "HU-0001"]))
    }
}

/// 合成内容源（屏幕投影删了之后不再借屏幕镜像源）：一开始出一个带协商尺寸的关键帧，
/// 之后不再出帧，直到被叫停才结束。
private final class SteadySource: ProjectionSource, @unchecked Sendable {
    let id = SourceID("synthetic.steady")
    let capabilities = SourceCapabilities(
        codecs: [.h264], maxWidth: 3840, maxHeight: 2160, maxFPS: 60, providesAudio: false)
    private let lock = NSLock()
    private var continuation: AsyncStream<MediaFrame>.Continuation?

    func start(prefer: NegotiatedFormat, env: RuntimeEnv) async throws -> AsyncStream<MediaFrame> {
        let (stream, continuation) = AsyncStream<MediaFrame>.makeStream()
        lock.withLock { self.continuation = continuation }
        let keyframe = SyntheticH264.keyframe(
            displayWidth: prefer.width, displayHeight: prefer.height, payload: Data([0x01]))
        continuation.yield(.video(VideoFrame(codec: .h264, annexB: keyframe, ptsNanos: 0, keyframe: true)))
        return stream
    }

    func inject(_ event: InputEvent) async {}

    func stop() async {
        lock.withLock { continuation }?.finish()
    }
}

private func isStreaming(_ controller: CastController) async -> Bool {
    if case .streaming? = await controller.snapshot.session?.phase { return true }
    return false
}

/// 展示层读真控制器推出来的快照：发现 → 投屏 → 记住，失败归因，权限被拒，手动地址。
final class PresentationFlowTests: XCTestCase {
    private let chinese = CastPresentation(copy: .chineseSimplified)

    func testCastingReadsRightAtEveryStep() async throws {
        let world = World()
        world.startCar()
        let controller = world.controller()
        await controller.startDiscovery()
        world.announceCar()
        try await waitUntil("车机出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }

        let discovered = await controller.snapshot
        let home = chinese.home(discovered)
        XCTAssertEqual(home.nearby.map { chinese.displayName(of: $0.peer) }, ["我的车"])
        XCTAssertEqual(home.nearby.map { chinese.subtitle(of: $0) }, [nil], "默认的车机连接方式不写协议名")
        XCTAssertFalse(home.showsSearchHelp)

        await controller.cast(to: try XCTUnwrap(home.nearby.first))
        let connectingSnapshot = await controller.snapshot.session
        let connecting = try XCTUnwrap(connectingSnapshot)
        XCTAssertEqual(chinese.status(of: connecting.phase, receiver: connecting.peer).title, "正在连接")

        try await waitUntil("出画面") { await isStreaming(controller) }
        let streamingSnapshot = await controller.snapshot.session
        let streaming = try XCTUnwrap(streamingSnapshot)
        let status = chinese.status(of: streaming.phase, receiver: streaming.peer)
        XCTAssertEqual(status.title, "正在投屏")
        XCTAssertEqual(status.detail, "1904 × 672 · 60 帧/秒 · H.264")

        try await waitUntil("记住这台车") { await controller.snapshot.receivers.rows.first?.isLastUsed == true }
        let afterStreaming = await controller.snapshot
        let remembered = try XCTUnwrap(afterStreaming.receivers.rows.first)
        XCTAssertEqual(chinese.subtitle(of: remembered), "上次连接")
        XCTAssertEqual(afterStreaming.lastReceiver?.name, "我的车")
        await controller.stopCasting()
    }

    /// 广播里有这台车，但它的邀请口没人听：失败页说「连不上」，红叉落在第二步。
    func testUnreachableCarFailsAtTheConnectStep() async throws {
        let world = World()
        let controller = world.controller()
        await controller.startDiscovery()
        world.announceCar()
        try await waitUntil("车机出现在列表里") { await controller.snapshot.receivers.rows.count == 1 }
        let listed = await controller.snapshot.receivers.rows.first
        await controller.cast(to: try XCTUnwrap(listed))
        try await waitUntil("连接失败") { await controller.snapshot.lastFailure != nil }

        let failure = await controller.snapshot.lastFailure
        let summary = chinese.failure(try XCTUnwrap(failure), receiver: nil)
        XCTAssertEqual(summary.title, "无法连接车机")
        XCTAssertEqual(summary.message, "无法访问车机。")
        let session = await controller.snapshot.session
        XCTAssertNil(session)
    }

    func testPermissionDenialShowsOneCard() async throws {
        let world = World()
        world.directory.denyPermission()
        let controller = world.controller()
        await controller.startDiscovery()
        try await waitUntil("报出没有本地网络权限") { await !controller.snapshot.receivers.issues.isEmpty }
        let denied = await controller.snapshot
        let layout = chinese.home(denied)
        XCTAssertTrue(layout.localNetworkDenied)
        XCTAssertFalse(layout.showsSearchHelp)
    }

    /// 表单提交的错误先后与控制器一致：协议 → 地址 → 端口；端口文字转不了整数也算端口错。
    func testManualSubmissionErrors() async throws {
        let controller = World().controller()
        let easyConn = SinkID("easyconn.reverse")
        let cases: [(String, String, SinkID, ManualReceiverError)] = [
            ("192.168.43.77", "10930", SinkID("没有这种协议"), .unknownProtocol),
            ("", "abc", easyConn, .invalidHost),
            ("a b", "10930", easyConn, .invalidHost),
            ("192.168.43.77", "abc", easyConn, .invalidPort),
            ("192.168.43.77", "70000", easyConn, .invalidPort),
            ("192.168.43.77", "", easyConn, .invalidPort),
        ]
        for (host, port, sink, expected) in cases {
            let error = await ManualConnection.submit(controller, host: host, port: port, via: sink)
            XCTAssertEqual(error, expected, "\(host) \(port) \(sink.raw)")
        }
        let untouched = await controller.snapshot.session
        XCTAssertNil(untouched, "不合法时什么都不改")

        let ok = await ManualConnection.submit(
            controller, host: " 192.168.43.77 ", port: " 10930 ", via: easyConn)
        XCTAssertNil(ok)
        // 那个地址上没有车机：首连失败会让会话自己结束，读快照时它可能已经没了，这时投的是哪里记在结束记录里。
        let snapshot = await controller.snapshot
        let peer = try XCTUnwrap(snapshot.session?.peer ?? snapshot.lastEnding?.peer, "提交成功就开始了一次投屏")
        XCTAssertEqual(peer.id, "192.168.43.77:10930", "地址与端口前后的空白去掉")
        XCTAssertEqual(chinese.displayName(of: peer), "192.168.43.77:10930")

        try await waitUntil("首连失败，会话自己结束") { await controller.snapshot.session == nil }
        let ended = await controller.snapshot
        XCTAssertEqual(ended.lastEnding?.peer.id, "192.168.43.77:10930")
        XCTAssertEqual(ended.failedPeer?.id, "192.168.43.77:10930", "失败页据此点名、回填手动连接的表单")
        await controller.stopCasting()
    }
}
