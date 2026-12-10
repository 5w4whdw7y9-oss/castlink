import BrowserReceiver
import CastLinkCore
import CastLinkPorts
import Foundation
import Simulation
import XCTest

/// 浏览器接收端「画面编多大跟着观众的窗口走」的整条路：观众经真实的 HTTP + WebSocket 连进来、报自己的窗口，
/// 宿经 `formatChanges` 报出它要的尺寸，编排器让内容源按新尺寸重来，观众收到的码流中途换尺寸。
///
/// 要求：观众看到的画面按次序一帧不坏，换尺寸的第一帧是关键帧；不重连；喊停时在等的那次改动不留下定时器；
/// 内容源换不了尺寸的话，这次投屏以「协商失败」结束（所以这个开关只能配给换得了尺寸的源）。
/// 「什么时候改、改成多少」的细账在 `BrowserWindowFollowingTests`（虚拟时钟）；这里走真实时间，稳定期给 50 毫秒。
final class BrowserWindowFollowingScenarioTests: XCTestCase {
    private struct Running {
        let world: FaultWorld
        let viewers: ScriptedBrowserViewers
        let source: ScriptedSource
        let log: SessionLog
        let run: Outcome<Void>
    }

    private func startStreaming() async throws -> Running {
        let world = FaultWorld()
        var configuration = BrowserHTTPListener.Configuration()
        configuration.additionalHosts = ["phone"]
        configuration.requestHeadTimeout = .milliseconds(300)
        let sink = BrowserReceiverSink.http(
            port: 8080, bind: "phone",
            preferred: NegotiatedFormat(width: 1280, height: 720, fps: 30, videoCodec: .h264, hasAudio: true),
            sizing: .followsLargestWindow(minimumChange: 0.2, settle: .milliseconds(50)),
            configuration: configuration)
        let source = ScriptedSource(audio: true)
        let log = SessionLog()
        let env = world.env
        let peer = DiscoveredPeer(id: "browser-receiver", name: "browser", sinkID: sink.id)
        let run = Outcome {
            try await SessionCoordinator().run(
                source: source, sink: sink, peer: peer, env: env, maxReconnects: 2, backoff: .milliseconds(5),
                onEvent: { log.record($0) })
        }
        try await waitUntil("开始推流") { log.count("streaming") >= 1 || run.isDone }
        if let error = run.error { throw error }
        source.startTicking(audio: true)
        return Running(
            world: world, viewers: ScriptedBrowserViewers(fabric: world.wire), source: source, log: log,
            run: run)
    }

    private func stop(_ running: Running, _ what: String) async throws {
        running.run.cancel()
        await running.source.stop()
        let run = running.run
        try await waitUntil("\(what)：喊停后编排器收尾", timeoutSeconds: 10) { run.isDone }
        await running.world.clock.assertNothingIsLeftToExpire("\(what)：喊停返回时")
        await running.viewers.shutdown()
        await running.world.assertNothingLeftBehind(what)
    }

    private func sourceSize(_ running: Running) -> String {
        running.source.negotiated.map { "\($0.width)x\($0.height)" } ?? "没启动"
    }

    private func assertCleanPicture(_ running: Running, viewer: Int, _ what: String) async {
        let frames = await running.viewers.frames(viewer)
        XCTAssertTrue(frames.firstIsKeyframe && frames.isClean, "\(what)：观众 \(viewer) 看到的 \(frames.summary)")
    }

    /// 观众的窗口比配置的小：一连上就按它的窗口编；窗口再变小，停一下之后跟着变。全程不重连，画面一帧不坏。
    func testTheEncodeSizeFollowsTheViewersWindow() async throws {
        let running = try await startStreaming()
        let (viewers, source) = (running.viewers, running.source)
        let viewer = try await viewers.join(window: (954, 672))
        try await waitUntil("内容源改按窗口的尺寸出") { source.negotiated?.width == 954 }
        XCTAssertEqual(sourceSize(running), "954x672")
        try await waitUntil("观众收到新尺寸的画面") { await viewers.pictureSizes(viewer).last == "954x672" }

        await viewers.resize(viewer, width: 640, height: 360)
        try await waitUntil("窗口变小并停下之后，内容源跟着改") { source.negotiated?.width == 640 }
        try await waitUntil("观众收到更小的画面") { await viewers.pictureSizes(viewer).last == "640x360" }
        let before = await viewers.frames(viewer).count
        try await waitUntil("之后画面接着走") { await viewers.frames(viewer).count >= before + 20 }

        await assertCleanPicture(running, viewer: viewer, "窗口变了两次")
        XCTAssertEqual(
            source.formatsReformattedTo.map { "\($0.width)x\($0.height)" }, ["954x672", "640x360"])
        XCTAssertEqual(source.startCount, 1, "内容源在原来的帧流上换尺寸")
        XCTAssertEqual(running.log.count("interrupted"), 0, "不重连")
        try await stop(running, "窗口变了两次之后")
    }

    /// 差不到两成的窗口变化不改尺寸。
    func testASmallWindowChangeDoesNotTouchTheSource() async throws {
        let running = try await startStreaming()
        let (viewers, source) = (running.viewers, running.source)
        let viewer = try await viewers.join(window: (954, 672))
        try await waitUntil("内容源改按窗口的尺寸出") { source.negotiated?.width == 954 }

        await viewers.resize(viewer, width: 1000, height: 700)
        let before = await viewers.frames(viewer).count
        try await waitUntil("画面接着走（已经过了稳定期）") { await viewers.frames(viewer).count >= before + 60 }
        XCTAssertEqual(sourceSize(running), "954x672", "差不到两成：不改")
        XCTAssertEqual(source.formatsReformattedTo.count, 1)
        await assertCleanPicture(running, viewer: viewer, "小幅改窗口")
        try await stop(running, "小幅改窗口之后")
    }

    /// 两个观众：按窗口大的那个编；大的走了，按剩下的那个编。小窗口的观众全程画面不坏。
    func testTheLargestViewerDecidesAndLeavingLowersTheSize() async throws {
        let running = try await startStreaming()
        let (viewers, source) = (running.viewers, running.source)
        let small = try await viewers.join(window: (640, 360))
        try await waitUntil("先按小窗口编") { source.negotiated?.width == 640 }
        let large = try await viewers.join(window: (1200, 700))
        try await waitUntil("大窗口的观众来了：改按它编") { source.negotiated?.width == 1200 }
        try await waitUntil("两位都收到大尺寸的画面") {
            let first = await viewers.pictureSizes(small).last
            let second = await viewers.pictureSizes(large).last
            return first == "1200x700" && second == "1200x700"
        }

        await viewers.leave(large)
        try await waitUntil("大窗口的走了：改回按小窗口编") { source.negotiated?.width == 640 }
        try await waitUntil("小窗口的观众收到小尺寸的画面") { await viewers.pictureSizes(small).last == "640x360" }
        await assertCleanPicture(running, viewer: small, "别的观众来了又走")
        // 他连上的那一刻接收端手里要是还留着刚才的关键帧（起步尺寸的），他先从那一幅接上，随后才是按他的
        // 窗口编的——留没留着看他连上时离上一个关键帧多远，这里不定；之后的三段是定的。
        let sizes = await viewers.pictureSizes(small)
        XCTAssertEqual(
            Array(sizes.drop { $0 == "1280x720" }), ["640x360", "1200x700", "640x360"],
            "小窗口的观众先后看到的尺寸：\(sizes)")
        XCTAssertLessThanOrEqual(sizes.count, 4, "起步尺寸的那一幅最多在最前面出现一次：\(sizes)")
        XCTAssertEqual(running.log.count("interrupted"), 0)
        try await stop(running, "大窗口的观众来了又走之后")
    }

    /// 窗口刚变、还在等它稳定的时候喊停：限时收尾，不留定时器。
    func testStopWhileAChangeIsStillSettlingLeavesNoTimerBehind() async throws {
        let running = try await startStreaming()
        let (viewers, source) = (running.viewers, running.source)
        let viewer = try await viewers.join(window: (954, 672))
        try await waitUntil("内容源改按窗口的尺寸出") { source.negotiated?.width == 954 }
        for round in 0..<20 {
            // 一会儿大一会儿小，每次都差出两成：一直有一个在等稳定的。
            await viewers.resize(
                viewer, width: round % 2 == 0 ? 500 : 900, height: round % 2 == 0 ? 300 : 600)
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        try await stop(running, "窗口还在变的时候喊停")
    }

    /// 内容源中途换不了尺寸：观众的窗口一要别的尺寸，这次投屏就以「协商失败」结束，什么都不留下。
    /// 这是编排器定的规矩（按旧尺寸出的画面，要新尺寸的接收端不一定解得了）；所以这个开关只配给换得了尺寸的源。
    func testASourceThatCannotReformatEndsTheCastWhenAWindowAsksForAnotherSize() async throws {
        let running = try await startStreaming()
        running.source.refuseReformat()
        _ = try await running.viewers.join(window: (954, 672))
        let run = running.run
        try await waitUntil("投屏自己结束") { run.isDone }
        guard case .negotiationFailed? = run.error as? ProtocolError else {
            return XCTFail("应当以协商失败结束，实际是 \(String(describing: run.error))")
        }
        XCTAssertEqual(running.source.stopCount, 1)
        XCTAssertEqual(running.world.clock.pendingTimers, 0)
        await running.viewers.shutdown()
        await running.world.assertNothingLeftBehind("内容源换不了尺寸、投屏结束之后")
    }
}
