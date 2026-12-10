import BinaryPlist
import BrowserReceiver
import CarPlayCrypto
import CarPlayLoopback
import CastLinkCore
import CastLinkPorts
import Foundation
import XCTest

@testable import Simulation

/// 整机全链路（画面）：虚拟 iPhone 投 CarPlay（配对 + 加密投屏流）→ `CarPlayLoopbackSource` →
/// `SessionCoordinator` → `BrowserReceiverSink` → 车机浏览器。
///
/// 不只看「跑通」，逐帧核对浏览器收到的内容：哪一帧、什么顺序、关键帧还是差分帧、字节对不对。
/// CarPlay 开流时先单独发一份 SPS/PPS，头一个关键帧不自带（89/89 读到；按个数推：后来的关键帧自己也不带，不是直接读到的；
/// 本虚拟手机按关键帧不自带参数集发以把补齐链路测严）——浏览器拿到的关键帧
/// 必须已经被补齐参数集，否则解码器起不来。两条解码路径（WebCodecs 直传 / MSE 的 fMP4）都要对。
final class FullChainCarPlayToBrowserTests: XCTestCase {
    private let sps = Data([0x67, 0x42, 0x00, 0x1F, 0xAB])
    private let pps = Data([0x68, 0xCE, 0x3C, 0x80])
    private let startCode = Data([0, 0, 0, 1])

    /// 接入一位观众并确认它的 `ready` 已被处理（同一位观众的消息按序处理：pong 回来了，ready 就处理过了）。
    private func join(_ listener: InMemoryBrowserListener, decoder: String) async throws -> VirtualCarBrowser
    {
        let browser = VirtualCarBrowser(channel: listener.connectViewer())
        await browser.start()
        await browser.sendReady(decoder: decoder)
        await browser.sendPing(t0: 1)
        try await waitUntil("观众（\(decoder)）就绪") { await browser.pongCount == 1 }
        return browser
    }

    func testEveryFrameArrivesInOrderWithParameterSetsOnTheKeyframe() async throws {
        let fabric = InMemoryFabric()
        let env = RuntimeEnv(clock: VirtualClock(), random: DeterministicRandom(), fabric: fabric)
        let listener = InMemoryBrowserListener()
        let sink = BrowserReceiverSink(nowMicros: { 1_000 }, makeListener: { _ in listener })

        let accessory = CarPlayCrypto.generateEd25519()
        let controllerKeys = CarPlayCrypto.generateEd25519()
        let controllerID = Data("iphone".utf8)
        let source = CarPlayLoopbackSource(
            accessoryID: Data("castlink".utf8),
            accessoryLTSK: accessory.privateKey, accessoryLTPK: accessory.publicKey,
            knownControllers: [controllerID: controllerKeys.publicKey])

        var peers: [DiscoveredPeer] = []
        for await peer in sink.discover(env: env) { peers.append(peer) }
        let peer = try XCTUnwrap(peers.first)
        let coordinator = SessionCoordinator()
        let pipeline = Task {
            try await coordinator.run(source: source, sink: sink, peer: peer, env: env)
        }
        defer { pipeline.cancel() }

        // 两位观众先就位：一位走 WebCodecs，一位走 MSE。
        let direct = try await join(listener, decoder: "webcodecs")
        let mse = try await join(listener, decoder: "mse")

        // 手机投三帧：一个 IDR、两个差分帧，负载各不相同。
        let idrNAL = Data([0x65, 0x88, 0x01, 0xA1])
        let delta1NAL = Data([0x41, 0x9A, 0x02, 0xB2])
        let delta2NAL = Data([0x41, 0x9A, 0x03, 0xC3, 0xC4])
        let phone = VirtualCarPlayPhone(
            controllerID: controllerID, controllerLTSK: controllerKeys.privateKey,
            accessoryLTPK: accessory.publicKey, streamConnectionID: 9)
        var projected = false
        for _ in 0..<800 where !projected {
            do {
                try await phone.project(
                    env: env, host: "carplay-receiver", sps: sps, pps: pps,
                    frames: [startCode + idrNAL, startCode + delta1NAL, startCode + delta2NAL],
                    closeMedia: false)
                projected = true
            } catch is TransportError {
                try await Task.sleep(nanoseconds: 5_000_000)
            }
        }
        XCTAssertTrue(projected, "虚拟 iPhone 应能连上回环接收端")

        // ---- WebCodecs 观众：Annex-B 直传 ----
        try await waitUntil("WebCodecs 观众收齐 3 帧") { await direct.videoCount() == 3 }
        let frames = await direct.videoFrames
        XCTAssertEqual(frames.map(\.keyframe), [true, false, false], "参数集那一帧不是画面，不下发")
        XCTAssertEqual(
            frames[0].data, startCode + sps + startCode + pps + startCode + idrNAL,
            "关键帧必须自带参数集（CarPlay 的 IDR 本身不带，要由发送侧补上）")
        XCTAssertEqual(frames[1].data, startCode + delta1NAL)
        XCTAssertEqual(frames[2].data, startCode + delta2NAL)
        let directCodec = await direct.formatCodec
        XCTAssertEqual(directCodec, "h264")

        // ---- MSE 观众：fMP4 ----
        try await waitUntil("MSE 观众收齐 3 个片段") { await mse.fmp4FragmentCount() == 3 }
        let initSegments = await mse.fmp4InitSegments
        let fragments = await mse.fmp4Fragments
        let keyFlags = await mse.fmp4KeyFlags
        let mseCodec = await mse.formatCodec
        let mseDecoder = await mse.formatDecoder
        XCTAssertEqual(initSegments.count, 1, "参数集没变，init 段只发一次")
        XCTAssertEqual(mseDecoder, "mse")
        XCTAssertEqual(mseCodec, "avc1.42001F", "codecs 串取自 SPS 的档次/约束位/级别字节")
        XCTAssertEqual(keyFlags, [true, false, false])
        // init 段里是 avcC（带着同一组 SPS/PPS）；样本是 4 字节长度前缀的切片，不带参数集。
        let initSegment = try XCTUnwrap(initSegments.first)
        XCTAssertNotNil(initSegment.range(of: Data("avcC".utf8)))
        XCTAssertNotNil(initSegment.range(of: sps))
        XCTAssertNotNil(initSegment.range(of: pps))
        for (fragment, nal) in zip(fragments, [idrNAL, delta1NAL, delta2NAL]) {
            let prefixed = Data([0, 0, 0, UInt8(nal.count)]) + nal
            XCTAssertNotNil(fragment.range(of: prefixed), "片段里应有这一帧的切片（长度前缀 + NAL）")
            XCTAssertNil(fragment.range(of: sps), "参数集只在 init 段里")
        }

        // ---- 晚来的观众：流中间加入。最近那个关键帧和它之后的帧还留在接收端手里（这里的钟不走，一直算新）：
        // 从它接上、当场有画面，和先到的拿到的一样；不向手机要关键帧（要一次手机就把编码器重建一次）----
        func keyframeRequests() async -> Int {
            await phone.commands.received.filter { value in
                guard case .dict(let dict) = value else { return false }
                return dict["type"] == .string("forceKeyFrame")
            }.count
        }
        @Sendable func nightModeCommands() async -> Int {
            await phone.commands.received.filter { value in
                guard case .dict(let dict) = value else { return false }
                return dict["type"] == .string("setNightMode")
            }.count
        }
        // 先数「它来之前」要过几次：手机这头是另一个任务在收命令，先到的两位就位时要的那一次可能还在路上——
        // 当场去数会少数一次，等它后来到了就算到「晚来的观众」头上（快等模式下红过：手机一共只收到一次，是在
        // 数完之后到的）。所以先在事件通道上走一条昼夜命令、等它到：命令是按先后到的，它到了，排在它前面的就都
        // 记上了。走之前先等事件通道挂上（手机收到了开场的那一条昼夜）：没挂着时昼夜是不排队的，这一条会白发，
        // 而后来挂上时带的是「开场」，不算在收到的命令里——下面就永远等不到（同样红过）。
        try await waitUntil("事件通道挂上了") { await phone.commands.openings.count == 1 }
        let marks = await nightModeCommands()
        await source.inject(.nightMode(true))
        try await waitUntil("之前的命令都到了手机") { await nightModeCommands() == marks + 1 }
        let requestsBefore = await keyframeRequests()
        let late = try await join(listener, decoder: "webcodecs")
        try await waitUntil("晚来的观众从留着的那一段接上") { await late.videoCount() == 3 }
        let lateFrames = await late.videoFrames
        XCTAssertEqual(lateFrames.map(\.data), frames.map(\.data), "关键帧自带参数集，后面两帧一帧不缺")
        XCTAssertEqual(lateFrames.map(\.keyframe), [true, false, false])
        // 它的 ready 已经处理完（`join` 等过它的 pong）；手机那头的事件通道上再走一条昼夜命令，排在它后面
        // 到了手机，中间没有多出关键帧请求。
        await source.inject(.nightMode(false))
        try await waitUntil("之后的一条命令到了手机") { await nightModeCommands() == marks + 2 }
        let requestsAfter = await keyframeRequests()
        XCTAssertEqual(requestsAfter, requestsBefore, "没为晚来的观众向手机要关键帧")

        await source.stop()
    }
}
