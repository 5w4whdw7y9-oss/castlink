import BrowserReceiver
import CastLinkCore
import CastLinkPorts
import Foundation
import PosixNetworking
import Simulation
import SystemRuntime
import WebSocketCodec
import XCTest

/// 浏览器接收端整链跑在**真 TCP**（回环口）上：真实 socket + 真实 HTTP/1.1 + 真实 WebSocket 帧。
/// 与 `castlink-preview` 用的是同一套组件；差别只是这里的「浏览器」是 `VirtualCarBrowser`（不解码）。
final class BrowserReceiverOverTCPTests: XCTestCase {
    private actor Inputs {
        private(set) var events: [InputEvent] = []
        func add(_ event: InputEvent) { events.append(event) }
        func touches() -> [TouchEvent] {
            events.compactMap { if case .touch(let touch) = $0 { return touch } else { return nil } }
        }
        func keyframeRequests() -> Int { events.filter { $0 == .keyframeRequest }.count }
    }

    private final class PortBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: UInt16 = 0
        func set(_ port: UInt16) { lock.withLock { value = port } }
        var port: UInt16 { lock.withLock { value } }
    }

    private struct WaitTimeout: Error {}

    private func waitUntil(
        _ what: String, file: StaticString = #filePath, line: UInt = #line,
        _ condition: @Sendable () async -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(30)
        while !(await condition()) {
            if Date() >= deadline {
                XCTFail("等待超时：\(what)", file: file, line: line)
                throw WaitTimeout()
            }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    // x264 真实参数集（64x48 Baseline）。
    private let sps = Data([
        0x67, 0x42, 0xC0, 0x0A, 0xD9, 0x04, 0x7B, 0x01, 0x10, 0x00, 0x00, 0x03, 0x00, 0x10, 0x00, 0x00,
        0x03, 0x03, 0xC0, 0xF1, 0x22, 0x64, 0x80,
    ])
    private let pps = Data([0x68, 0xCB, 0x83, 0xCB, 0x20])
    private let startCode = Data([0, 0, 0, 1])

    private func keyframe(payload: Int = 3) -> MediaFrame {
        let idr = Data([0x65, 0x88]) + Data(repeating: 0x5A, count: payload)
        return .video(
            VideoFrame(
                codec: .h264, annexB: startCode + sps + startCode + pps + startCode + idr, ptsNanos: 0,
                keyframe: true))
    }

    private func delta() -> MediaFrame {
        .video(
            VideoFrame(
                codec: .h264, annexB: startCode + Data([0x41, 0x9A, 0x38]), ptsNanos: 1, keyframe: false))
    }

    private struct Stack {
        let fabric: PosixTransportFabric
        let session: any SinkSession
        let port: UInt16
        let inputs: Inputs
        var host: String { "127.0.0.1:\(port)" }
        var endpoint: TransportEndpoint { TransportEndpoint(host) }
    }

    /// - Parameter viewerAdmission: 按来源地址收连接的判断；不给就都收。
    private func start(viewerAdmission: PeerAdmission? = nil) async throws -> Stack {
        let fabric = PosixTransportFabric()
        let env = RuntimeEnv(clock: SystemClock(), random: SystemRandom(), fabric: fabric)
        let box = PortBox()
        let sink = BrowserReceiverSink.http(
            port: 0, bind: "127.0.0.1",
            configuration: BrowserHTTPListener.Configuration(viewerAdmission: viewerAdmission),
            onListening: { box.set($0) })
        var peers: [DiscoveredPeer] = []
        for await peer in sink.discover(env: env) { peers.append(peer) }
        let session = try await sink.connect(to: try XCTUnwrap(peers.first), env: env)
        addTeardownBlock { await session.teardown() }
        XCTAssertGreaterThan(box.port, 0)
        let inputs = Inputs()
        Task { for await event in session.inputEvents { await inputs.add(event) } }
        return Stack(fabric: fabric, session: session, port: box.port, inputs: inputs)
    }

    private func browser(_ stack: Stack, decoder: String, id: String = "tcp-viewer") async throws
        -> VirtualCarBrowser
    {
        let before = await stack.inputs.keyframeRequests()
        let transport = try await stack.fabric.connect(to: stack.endpoint)
        let host = stack.host
        let channel = try await PosixTransportTests.withTimeout("WebSocket 握手") {
            try await WebSocketClientChannel.connect(
                over: transport, host: host, origin: "http://\(host)", random: SystemRandom())
        }
        let browser = VirtualCarBrowser(channel: channel, viewerID: id)
        await browser.start()
        await browser.sendReady(decoder: decoder)
        let inputs = stack.inputs
        try await waitUntil("\(id) 的 ready 引发关键帧请求") { await inputs.keyframeRequests() > before }
        return browser
    }

    func testPageIsServedOverRealTCP() async throws {
        let stack = try await start()
        let transport = try await stack.fabric.connect(to: stack.endpoint)
        let host = stack.host
        let response = try await PosixTransportTests.withTimeout("HTTP 响应") {
            try await VirtualHTTPClient.get("/", host: host, over: transport)
        }
        XCTAssertEqual(response.status, 200)
        XCTAssertEqual(response.headers["content-type"], "text/html; charset=utf-8")
        XCTAssertEqual(response.body, Data(BrowserReceiverPage.html.utf8), "整页逐字节送达后才关连接")
    }

    func testMseStreamAndTouchOverRealTCP() async throws {
        let stack = try await start()
        let viewer = try await browser(stack, decoder: "mse")

        // 一个 300KB 的关键帧（1080p IDR 的量级）+ 一串差分帧：验证大帧不被截断、顺序不乱。
        try await stack.session.send(keyframe(payload: 300_000))
        for _ in 0..<50 { try await stack.session.send(delta()) }
        try await waitUntil("51 片全部经 TCP 到达") { await viewer.fmp4FragmentCount() == 51 }

        let codec = await viewer.formatCodec
        let width = await viewer.formatWidth
        XCTAssertEqual(codec, "avc1.42C00A")
        XCTAssertEqual(width, 64)
        let flags = await viewer.fmp4KeyFlags
        XCTAssertEqual(flags, [true] + Array(repeating: false, count: 50))
        let fragments = await viewer.fmp4Fragments
        XCTAssertGreaterThan(try XCTUnwrap(fragments.first).count, 300_000, "大关键帧完整送达")
        let initSegments = await viewer.fmp4InitSegments
        XCTAssertEqual(initSegments.count, 1)

        await viewer.sendTouch(id: 2, x: 0.1, y: 0.9)
        let inputs = stack.inputs
        try await waitUntil("触控经 TCP 回传") { await inputs.touches().count == 1 }
        let touches = await inputs.touches()
        XCTAssertEqual(touches.first?.point, NormalizedPoint(x: 0.1, y: 0.9))
        XCTAssertEqual(touches.first?.pointerID, 0, "浏览器触点 id 2 → 第一根手指 = 槽位 0")
    }

    func testTwoViewersWithDifferentDecodersOverRealTCP() async throws {
        let stack = try await start()
        let mse = try await browser(stack, decoder: "mse", id: "mse")
        let webcodecs = try await browser(stack, decoder: "webcodecs", id: "wc")
        try await stack.session.send(keyframe())
        try await stack.session.send(delta())
        try await waitUntil("两个观众各自收到自己格式的两帧") {
            let a = await mse.fmp4FragmentCount()
            let b = await webcodecs.videoCount()
            return a == 2 && b == 2
        }
        let annexB = await webcodecs.videoFrames
        XCTAssertEqual(annexB.map(\.keyframe), [true, false])
    }

    func testCrossOriginIsRejectedOverRealTCP() async throws {
        let stack = try await start()
        let transport = try await stack.fabric.connect(to: stack.endpoint)
        let host = stack.host
        do {
            _ = try await PosixTransportTests.withTimeout("握手应被拒") {
                try await WebSocketClientChannel.connect(
                    over: transport, host: host, origin: "http://evil.example", random: SystemRandom())
            }
            XCTFail("跨源 WebSocket 必须被拒")
        } catch let error as WebSocketError {
            XCTAssertEqual(error, .protocolViolation("握手被拒（状态 403）"))
        }
    }

    /// 按来源地址收连接，对端地址是真套接字报的：回环口上连过来的报 `127.0.0.1`，「只收回环」收它——
    /// 页面拿得到，推流连得上。
    func testLoopbackOnlyAdmissionServesAPeerOnTheLoopbackOverRealTCP() async throws {
        let stack = try await start(viewerAdmission: PeerAdmissions.loopbackOnly)
        let transport = try await stack.fabric.connect(to: stack.endpoint)
        let host = stack.host
        let response = try await PosixTransportTests.withTimeout("HTTP 响应") {
            try await VirtualHTTPClient.get("/", host: host, over: transport)
        }
        XCTAssertEqual(response.status, 200)
        let viewer = try await browser(stack, decoder: "webcodecs")
        try await stack.session.send(keyframe())
        try await waitUntil("回环上的观众收到画面") { await viewer.videoFrames.count == 1 }
    }

    /// 判断里没列这一头的地址：连接被关，一个字节都不回（连请求都没读）。
    func testAPeerTheAdmissionDoesNotListIsClosedUnansweredOverRealTCP() async throws {
        // 192.0.2.1 是文档专用地址，回环口上连过来的不会是它。
        let stack = try await start(viewerAdmission: PeerAdmissions.only(["192.0.2.1"]))
        let transport = try await stack.fabric.connect(to: stack.endpoint)
        // 对面可能已经把连接关了，这一下发不发得出去都行。
        try? await transport.send(Data("GET / HTTP/1.1\r\nHost: \(stack.host)\r\n\r\n".utf8))
        let received = try await PosixTransportTests.withTimeout("读到对面关连接") { () -> Data in
            var received = Data()
            for await chunk in transport.incoming { received.append(chunk) }
            return received
        }
        XCTAssertEqual(received.count, 0, "没收的连接一个字节都不回")
    }

    func testTeardownClosesViewerAndReleasesPort() async throws {
        let stack = try await start()
        let viewer = try await browser(stack, decoder: "webcodecs")
        await stack.session.teardown()
        try await waitUntil("观众连接被服务端关闭") { await viewer.closed }
        // 端口已释放：同一端口可以马上再起一个服务。
        let again = try stack.fabric.listen(on: stack.endpoint)
        XCTAssertEqual(again.port, stack.port)
        await again.close()
    }
}
